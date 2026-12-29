# Copyright (C) 2026 Toit contributors.
#
# The mutants of the devices' model-checker families (sourced by run.sh at
# the end of its first phase): the EC618's allocator (cmpctmalloc and its
# heap_7.c glue, the CBMC jobs and the ESBMC jobs that extract from it), the
# EC618's OS glue (heap range, page backend, mailbox, thread map and spawn)
# and the ESP32 heap range, page backend and heap aggregation, each in its
# own device configuration (ILP32).
#
# These families prepare their inputs from the sources (awk extractions in
# their run.sh functions) and many of the sources are not under src/ (the
# EC618 toolchain, ESP-IDF), so cpp_violation does not reach them.
# device_mutant runs the family's own run.sh function on a mutated tree
# instead: a copy of the repository (links) in which the one file the
# extraction reads has its one occurrence of FROM replaced by TO, with the
# function's model-checker call (ec618_cbmc for CBMC, cpp_equivalence for
# ESBMC) replaced by a run of the same command line on the inputs prepared
# from that copy, classified like cpp_violation:
#   ok    the checker reports a violation of exactly PROPERTY (ESBMC: the
#         property under "Violated property:"; CBMC, which checks every
#         property: PROPERTY is the one description reported as FAILURE);
#   FAIL  the mutant verifies (a survivor), or another property fails.

# device_mutant_tree ROOT FILE FROM TO: ROOT becomes a tree of links to the
# repository in which FILE (relative to the repository) is a copy with its
# one occurrence of FROM replaced by TO (literal text); the directories
# leading to FILE are real directories of links.
device_mutant_tree() {
  local root="$1" file="$2" from="$3" to="$4" dir="" part parts
  rm -rf "$root"
  mkdir -p "$root" || return 1
  ln -s "$REPO_ROOT"/* "$root"/ || return 1
  IFS=/ read -ra parts <<< "$file"
  for part in "${parts[@]:0:${#parts[@]}-1}"; do
    dir="$dir/$part"
    rm "$root$dir" && mkdir "$root$dir" && ln -s "$REPO_ROOT$dir"/* "$root$dir"/ || return 1
  done
  rm "$root/$file" || return 1
  FROM="$from" TO="$to" perl -0pe '$n = s/\Q$ENV{FROM}\E/$ENV{TO}/g; END { exit($n == 1 ? 0 : 1) }' \
    "$REPO_ROOT/$file" > "$root/$file"
}

# device_mutant NAME HARNESS FILE PROPERTY FROM TO FAMILY-FUNCTION [ARGS...]:
# the mutant NAME/ILP32 of the family that the run.sh function
# FAMILY-FUNCTION ARGS prepares and runs (HARNESS: the harness it runs,
# without extension; FILE: the mutated file, relative to the repository).
device_mutant() {
  local job="$1" name="$1/ILP32" harness="$2" file="$3" property="$4" from="$5" to="$6"
  shift 6
  mc_select "$name" || return 0
  echo "$job" >> "$JOBS/mutant-names"
  local root="$ACXX_WORK/mutant-repo/$job" DM_PLAIN=""
  # First the family's function on the unmutated tree, at the same place, for
  # its input's hash (run.sh, mutant_changes).
  if [ $MUTANT_INPUTS = 1 ]; then
    DM_PLAIN="$ACXX_WORK/mutant-work/$job.plain"
    mkdir -p "$ACXX_WORK/mutant-work" && rm -f "$DM_PLAIN"
    device_mutant_tree "$root" "$file" "$from" "$from" ||
      { echo "FAIL  $name: the mutation does not apply once to $file"; return 1; }
    (
      SPAWN_JOB="" REPO_ROOT="$root" ACXX_WORK="$ACXX_WORK/mutant-work/$job" filter=""
      ec618_cbmc() { device_mutant_input_cbmc "$2" "$3" > "$DM_PLAIN"; }
      cpp_equivalence() { source ../env.sh; mutant_input "../harness/$4.cc" "${CXXV_FLAGS[@]}" -DTOIT_VERIFIED_CORE "--$3" "-DCXXV_WORD_BITS=$3" "${@:5}" > "$DM_PLAIN"; }
      CXXV_SRC="$root/src"
      "$@"
    ) > /dev/null 2>&1
  fi
  device_mutant_tree "$root" "$file" "$from" "$to" ||
    { echo "FAIL  $name: the mutation does not apply once to $file"; return 1; }
  (
    # (The checker's options are known only to the family's function: the
    # overrides below record the mutant for --list and in the ledger.)
    DM_NAME="$name" DM_JOB="$job" DM_HARNESS="$harness" DM_FILE="$file" DM_PROPERTY="$property"
    # The family's own selections are not checks of this job (its verdict
    # line names the mutant, which mc_select above recorded: spawner.sh).
    SPAWN_JOB=""
    DM_FROM="$from" DM_TO="$to" DM_WORK="$ACXX_WORK" DM_LOGS="$ACXX_WORK/logs" DM_RAN=
    # The family's function reads its sources under REPO_ROOT and prepares
    # its inputs under ACXX_WORK (the mutant's own directories); the filter
    # selected the mutant, not the family.
    REPO_ROOT="$root"
    ACXX_WORK="$ACXX_WORK/mutant-work/$job"
    filter=""
    ec618_cbmc() { device_mutant_cbmc "$@"; }
    cpp_equivalence() { device_mutant_esbmc "$@"; }
    "$@"
    status=$?
    if [ -z "$DM_RAN" ]; then
      echo "FAIL  $name: $* did not prepare its inputs from the mutated $file (status $status)"
      exit 1
    fi
    exit $status
  )
}

# device_mutant_input_cbmc INC HARNESS: mutant_input for a CBMC job (the
# harness as the EC618's GCC preprocesses it).
device_mutant_input_cbmc() {
  local text
  text=$(arm-none-eabi-gcc -std=c11 -E -P -w -mcpu=cortex-m3 -mthumb -Wno-builtin-macro-redefined -D__LINE__=0 "-I$1" \
    "-I$REPO_ROOT/toolchains/ec618/project/src/cmpctmalloc" "../harness/$2.c" 2> /dev/null) || return 1
  sha256sum <<< "$text" | cut -c1-16
}

# --list: the mutant's record, NAME/ABI HARNESS FILE PROPERTY FROM TO
# OPTIONS (as cpp_violation's), OPTIONS the checker's options other than
# its standard ones and the input.
device_mutant_list() {
  [ $LIST = 1 ] && list_record_mc "$DM_NAME" "$DM_HARNESS" "$DM_FILE" "$DM_PROPERTY" "$DM_FROM" "$DM_TO" \
    "$(mutant_options "$@")"
  return 0
}

# The verdict of the mutant's run (mc_run's MC_VERDICT, MC_REASON) for the
# checker $1 (cbmc or esbmc) and its log $2, recorded in the ledger with the
# options OPTIONS (device_mutant_list's).
device_mutant_verdict() {
  local checker="$1" log="$2" violated=0 failed detail=""
  shift 2
  if [ "$MC_VERDICT" = fail ] && [ "$MC_REASON" = "property violated" ]; then
    if [ "$checker" = cbmc ]; then
      # `[ID] line N DESCRIPTION: FAILURE` (unwinding assertions have one too).
      failed=$(sed -nE 's/^\[[^]]*\] (line [0-9]+ )?(.*): FAILURE$/\2/p' "$log" | sort -u)
      [ "$failed" = "$DM_PROPERTY" ] && violated=1
    else
      # (A first violation of another harness assertion is rechecked:
      # mc-verdict.sh; DM_COMMAND is the command line.)
      mc_expected_violation "$DM_NAME" "$log" "$DM_PROPERTY" "${DM_COMMAND[@]}" && violated=1
    fi
  fi
  if [ $violated = 1 ]; then
    MC_VERDICT=pass
    detail="violates: $DM_PROPERTY${MC_RECHECK_NOTE:-}"
  elif [ "$MC_VERDICT" = pass ]; then
    MC_VERDICT=fail MC_REASON="the mutant verifies (expected a violation of: $DM_PROPERTY)"
  elif [ "$MC_VERDICT" = fail ] && [ "$MC_REASON" = "property violated" ]; then
    MC_REASON="another property is violated (expected: $DM_PROPERTY)"
    [ "$checker" = cbmc ] && MC_REASON="$MC_REASON; failed: ${failed//$'\n'/ | }"
  fi
  # (The run's ledger, under the run's ACXX_WORK.)
  ACXX_WORK="$DM_WORK" mutant_record "$DM_NAME" "$DM_HARNESS" "$DM_PROPERTY" "$DM_FROM" "$DM_TO" "$@"
  mc_report "$DM_NAME" "$detail" "$log"
}

# ec618_cbmc NAME INC HARNESS UNWIND, for a mutant: the command line of
# run.sh's ec618_cbmc (the harness preprocessed by the EC618's GCC, CBMC
# with the same options), on the inputs INC prepared from the mutated tree.
device_mutant_cbmc() {
  local inc="$2" harness="$3" unwind="$4"
  DM_RAN=1
  [ "$harness" = "$DM_HARNESS" ] || { echo "FAIL  $DM_NAME: the family runs $harness, not $DM_HARNESS"; return 1; }
  source ../env.sh
  local log="$DM_LOGS/$DM_JOB-32.log"
  arm-none-eabi-gcc -std=c11 -E -mcpu=cortex-m3 -mthumb "-I$inc" \
    "-I$REPO_ROOT/toolchains/ec618/project/src/cmpctmalloc" "../harness/$harness.c" \
    -o "$inc/$harness.i" || { echo "FAIL  $DM_NAME: the harness does not preprocess"; return 1; }
  if [ $MUTANT_INPUTS = 1 ]; then
    ACXX_WORK="$DM_WORK" mutant_changes "$DM_NAME" "$(cat "$DM_PLAIN")" "$(device_mutant_input_cbmc "$inc" "$harness")" || return 1
  fi
  local -a solver_options=()
  local solver_tmp="${TMPDIR:-/tmp}" solver_path="$PATH"
  if ec618_solver_harness "$harness"; then
    # The pinned CaDiCaL, as run.sh's ec618_cbmc: required, never CBMC's
    # own solver instead (the options are part of the mutant's ledger hash).
    solver_options+=(--slice-formula --external-sat-solver cadical)
    solver_tmp="$inc"
    solver_path="$(ec618_solver "$DM_NAME")" || return 1
  fi
  local options=(--32 --unwinding-assertions --unwind "$unwind" "${solver_options[@]}")
  device_mutant_list "${options[@]}"
  MC_PLATFORM=ec618 TMPDIR="$solver_tmp" PATH="$solver_path" mc_run "$DM_NAME" "$log" "$CBMC_BIN/cbmc" "$inc/$harness.i" "${options[@]}"
  device_mutant_verdict cbmc "$log" "${options[@]}"
}

# cpp_equivalence JOB ABI BITS HARNESS [OPTIONS...], for a mutant: the
# command line of run.sh's cpp_equivalence, with src/ of the mutated tree.
device_mutant_esbmc() {
  local abi="$2" bits="$3" harness="$4"
  shift 4
  DM_RAN=1
  [ "$harness" = "$DM_HARNESS" ] || { echo "FAIL  $DM_NAME: the family runs $harness, not $DM_HARNESS"; return 1; }
  [ "$abi" = ILP32 ] || { echo "FAIL  $DM_NAME: the family runs at $abi"; return 1; }
  device_mutant_list "$@"
  local CXXV_SRC="$REPO_ROOT/src"
  source ../env.sh
  local log="$DM_LOGS/$DM_JOB-$bits.log"
  DM_COMMAND=("$ESBMC" "../harness/$harness.cc" "${CXXV_FLAGS[@]}" --std c++11 -DTOIT_VERIFIED_CORE
    "--$bits" "-DCXXV_WORD_BITS=$bits" --overflow-check "$@")
  if [ $MUTANT_INPUTS = 1 ]; then
    ACXX_WORK="$DM_WORK" mutant_changes "$DM_NAME" "$(cat "$DM_PLAIN")" "$(mutant_input "${DM_COMMAND[@]}")" || return 1
  fi
  mc_run "$DM_NAME" "$log" "${DM_COMMAND[@]}"
  device_mutant_verdict esbmc "$log" "$@"
}

EC618_CMPCT=toolchains/ec618/project/src/cmpctmalloc/cmpctmalloc.c
EC618_HEAP7=toolchains/ec618/project/src/heap_7.c

# gc-ec618-buckets: find_nonempty_bucket's first mask also drops the bucket
# it starts at (an off-by-one in the shift), so an occupied starting bucket
# is skipped: "never skip an earlier occupied eligible bucket".
spawn device_mutant gc-ec618-buckets-skip-start ec618_buckets "$EC618_CMPCT" \
  "never skip an earlier occupied eligible bucket" \
  "heap->free_list_bits[word] & (UINT32_MAX >> (index & 31))" \
  "heap->free_list_bits[word] & (UINT32_MAX >> (index & 31) >> 1)" \
  ec618_buckets buckets

# gc-ec618-allocation_size: the packed size of a small block is reported
# with its header (the header no longer subtracted): "aligned and unaligned
# small allocations use the packed block size".
spawn device_mutant gc-ec618-allocation_size-with-header ec618_allocation_size "$EC618_CMPCT" \
  "aligned and unaligned small allocations use the packed block size" \
  "size_t size = get_size(header) - sizeof(header_t);" \
  "size_t size = get_size(header);" \
  ec618_buckets allocation_size

# gc-ec618-aligned: a page-aligned request asks the page allocator for its
# byte count shifted down to pages (rounded down, the remainder lost):
# "forward exact alignment and rounded page count under the calling tag".
spawn device_mutant gc-ec618-aligned-pages-rounded-down ec618_aligned "$EC618_CMPCT" \
  "forward exact alignment and rounded page count under the calling tag" \
  "page_alloc(heap, pages_for_bytes(size), alignment" \
  "page_alloc(heap, size >> PAGE_SIZE_SHIFT, alignment" \
  ec618_buckets aligned

# gc-ec618-coalesce: freeing next to a free right neighbor publishes the
# merged block without the neighbor's extent: "merged extent includes
# exactly the free neighbors".
spawn device_mutant gc-ec618-coalesce-right-extent ec618_coalesce "$EC618_CMPCT" \
  "merged extent includes exactly the free neighbors" \
  "free_memory(heap, header, get_left_size(header), size + get_size(right));" \
  "free_memory(heap, header, get_left_size(header), size);" \
  ec618_buckets coalesce

# gc-ec618-fragments: a registered fragment adds its whole extent, arena
# header and sentinels included, to the heap's size: "account separately for
# the whole page run and each usable fragment interior".
spawn device_mutant gc-ec618-fragments-size-overhead ec618_fragments "$EC618_CMPCT" \
  "account separately for the whole page run and each usable fragment interior" \
  "heap->size += free_size;" \
  "heap->size += size;" \
  ec618_buckets fragments

# gc-ec618-growth: heap_grow no longer takes the arena's pages out of the
# heap's size before add_to_heap adds the arena's interior (the pages
# counted twice): "charge only the new arena bookkeeping".
spawn device_mutant gc-ec618-growth-size-twice ec618_growth "$EC618_CMPCT" \
  "charge only the new arena bookkeeping" \
  $'    heap->size -= pages * PAGE_SIZE;\n' "" \
  ec618_buckets growth

# gc-ec618-page-alloc: a page allocation clears its extent in bytes counted
# as words (four times the extent): "clear every word of the returned
# extent".
spawn device_mutant gc-ec618-page-alloc-clear-bytes ec618_page_alloc "$EC618_CMPCT" \
  "clear every word of the returned extent" \
  "clear_words((int *)result, (size_t)pages * PAGE_SIZE / sizeof(int));" \
  "clear_words((int *)result, (size_t)pages * PAGE_SIZE);" \
  ec618_page_operation alloc 5

# gc-ec618-page-alloc_commit: the head's tag is published after its
# continuation pages are marked: "publish the head and tag before the
# continuations".
spawn device_mutant gc-ec618-page-alloc_commit-tag-late ec618_page_alloc_commit "$EC618_CMPCT" \
  "publish the head and tag before the continuations" \
  $'    heap->pages[i].tag = tag;\n    fill_page_statuses(&heap->pages[i + 1], (size_t)pages - 1, PAGE_CONTINUED);\n' \
  $'    fill_page_statuses(&heap->pages[i + 1], (size_t)pages - 1, PAGE_CONTINUED);\n    heap->pages[i].tag = tag;\n' \
  ec618_page_operation alloc_commit 2

# gc-ec618-page-free: a released run with one free neighbor is counted as
# joining two runs (the either-neighbor branch decrements the run count):
# "restore released bytes and count the coalesced free runs".
spawn device_mutant gc-ec618-page-free-merge-count ec618_page_free "$EC618_CMPCT" \
  "restore released bytes and count the coalesced free runs" \
  "} else if (previous_is_free && next_is_free) {" \
  "} else if (previous_is_free || next_is_free) {" \
  ec618_page_operation free 6

# gc-ec618-page-free_commit: page_free refunds the released pages without
# the page size (pages as bytes): "restore the full byte extent and merge
# both neighboring free runs into one".
spawn device_mutant gc-ec618-page-free_commit-refund-pages ec618_page_free_commit "$EC618_CMPCT" \
  "restore the full byte extent and merge both neighboring free runs into one" \
  "heap->remaining += pages_freed * PAGE_SIZE;" \
  "heap->remaining += pages_freed;" \
  ec618_page_operation free_commit 3

# gc-ec618-page-realloc: a moved page allocation copies its old page count
# as bytes: "move the complete old payload to the new head".
spawn device_mutant gc-ec618-page-realloc-move-pages ec618_page_realloc "$EC618_CMPCT" \
  "move the complete old payload to the new head" \
  "memmove(destination, p, old_pages << PAGE_SIZE_SHIFT);" \
  "memmove(destination, p, old_pages);" \
  ec618_page_operation realloc 8

# gc-ec618-page-realloc_commit: shrinking frees from the last kept page on
# (an off-by-one in the start of the discarded tail): "release only the
# discarded tail when shrinking".
spawn device_mutant gc-ec618-page-realloc_commit-shrink-start ec618_page_realloc_commit "$EC618_CMPCT" \
  "release only the discarded tail when shrinking" \
  "fill_page_statuses(&heap->pages[page + new_pages], old_pages - new_pages, PAGE_FREE);" \
  "fill_page_statuses(&heap->pages[page + new_pages - 1], old_pages - new_pages, PAGE_FREE);" \
  ec618_page_operation realloc_commit 4

# gc-ec618-realloc_dispatch: a reallocation copies the requested size, not
# the smaller of the two extents (reads past a smaller source): "preserve
# exactly the common prefix of the two extents".
spawn device_mutant gc-ec618-realloc_dispatch-copy-request ec618_realloc_dispatch "$EC618_CMPCT" \
  "preserve exactly the common prefix of the two extents" \
  "memcpy(new_allocation, p, MIN(old_size, size));" \
  "memcpy(new_allocation, p, size);" \
  ec618_buckets realloc_dispatch

# gc-ec618-reclaim: returning an arena to the page allocator restores only
# one of its two sentinels to the heap's size: "restore arena overhead
# exactly on page return".
spawn device_mutant gc-ec618-reclaim-one-sentinel ec618_reclaim "$EC618_CMPCT" \
  "restore arena overhead exactly on page return" \
  "heap->size += sizeof(arena_t) + 2 * sizeof(header_t);" \
  "heap->size += sizeof(arena_t) + sizeof(header_t);" \
  ec618_buckets reclaim

# gc-ec618-split: an allocation clears only its rounded request, not the
# unsplit slack it reports as usable: "clear precisely the entire usable
# payload including unsplit slack".
spawn device_mutant gc-ec618-split-clear-rounded ec618_split "$EC618_CMPCT" \
  "clear precisely the entire usable payload including unsplit slack" \
  "clear_words((int *)result, (block_size - sizeof(header_t)) / sizeof(int));" \
  "clear_words((int *)result, (rounded_up - sizeof(header_t)) / sizeof(int));" \
  ec618_buckets split

# gc-ec618-stats: the page scan counts every allocated page head, arena
# pages too, as a direct allocation: "count each page run and direct
# allocation head exactly once".
spawn device_mutant gc-ec618-stats-arena-heads ec618_stats "$EC618_CMPCT" \
  "count each page run and direct allocation head exactly once" \
  "if (status == (uint32_t)PAGE_IN_USE) ++heads;" \
  "if (status != (uint32_t)PAGE_CONTINUED) ++heads;" \
  ec618_buckets stats

# gc-ec618-stats_report: the total block count is taken from the heap's
# counters, without the direct page heads: "report exact block counts".
spawn device_mutant gc-ec618-stats_report-total-heads ec618_stats_report "$EC618_CMPCT" \
  "report exact block counts" \
  "info->total_blocks = info->free_blocks + info->allocated_blocks;" \
  "info->total_blocks = heap->free_blocks + heap->allocated_blocks;" \
  ec618_buckets stats_report

# gc-ec618-thread-tags: clearing a task's tag keeps the task as the slot's
# owner (the slot is never freed): "change only the existing or first
# available slot; clear releases its owner".
spawn device_mutant gc-ec618-thread-tags-clear-owner ec618_thread_tags "$EC618_CMPCT" \
  "change only the existing or first available slot; clear releases its owner" \
  $'            if (value == NULL) tag_map[i].task = NULL;\n' "" \
  ec618_thread_tags
# The calling task is sampled before the scheduler is suspended: "sample the
# calling task while serialized".
spawn device_mutant gc-ec618-thread-tags-sample-unlocked ec618_thread_tags "$EC618_CMPCT" \
  "sample the calling task while serialized" \
  $'        multi_heap_lock();\n        set_thread_tag(xTaskGetCurrentTaskHandle(), value);' \
  $'        void *task = xTaskGetCurrentTaskHandle();\n        multi_heap_lock();\n        set_thread_tag(task, value);' \
  ec618_thread_tags

# gc-ec618-arena-init (ESBMC): cmpct_init clears the free-list bitmap's
# word count in bytes: "clear every free-list bitmap word".
spawn device_mutant gc-ec618-arena-init-bitmap-words ec618_arena_init "$EC618_CMPCT" \
  "clear every free-list bitmap word" \
  "memset(heap->free_list_bits, 0, sizeof(heap->free_list_bits));" \
  "memset(heap->free_list_bits, 0, BUCKET_WORDS);" \
  ec618_arena_init

# gc-ec618-arena-layout (ESBMC): the trailing remainder after the last page
# extends to the unaligned end of the arena: "add the exact trailing
# remainder once".
spawn device_mutant gc-ec618-arena-layout-tail-unaligned ec618_arena_layout "$EC618_CMPCT" \
  "add the exact trailing remainder once" \
  "rest = ROUND_DOWN(end_int, sizeof(header_t)) - end_of_last_page;" \
  "rest = end_int - end_of_last_page;" \
  ec618_arena_layout

# gc-heap-range-ec618 (ESBMC): the first registration no longer checks the
# heap again after suspending the scheduler (a heap registered in between
# is registered over): "register once under scheduler exclusion or during
# boot".
spawn device_mutant gc-heap-range-ec618-double-check ec618_heap_range "$EC618_HEAP7" \
  "register once under scheduler exclusion or during boot" \
  $'    if (heap == NULL) {\n        size_t size' $'    {\n        size_t size' \
  ec618_heap_range
# The GC range starts at the linker symbol, not at its first whole page:
# "cover exactly the whole linker-arena pages".
spawn device_mutant gc-heap-range-ec618-unaligned-start ec618_heap_range src/os_ec618.cc \
  "cover exactly the whole linker-arena pages" \
  "return {reinterpret_cast<void*>(pages.start), pages.size};" \
  "return {reinterpret_cast<void*>(start), pages.size};" \
  ec618_heap_range

# gc-pages-ec618 (ESBMC): allocate_pages passes the unrounded size to the
# allocator: "request the page-rounded extent under the available accounting
# tag".
spawn device_mutant gc-pages-ec618-unrounded device_page_backend src/os_ec618.cc \
  "request the page-rounded extent under the available accounting tag" \
  $'  size = Utils::round_up(size, TOIT_PAGE_SIZE);\n  HeapTagScope scope(ITERATE_CUSTOM_TAGS + TOIT_HEAP_MALLOC_TAG);\n  // aligned_alloc' \
  $'  HeapTagScope scope(ITERATE_CUSTOM_TAGS + TOIT_HEAP_MALLOC_TAG);\n  // aligned_alloc' \
  device_page_backend ec618

# gc-pages-esp32 (ESBMC): the heap metadata is allocated with the heap
# pages' capabilities: "select metadata capabilities using the metadata RAM
# setting".
spawn device_mutant gc-pages-esp32-metadata-caps device_page_backend src/os_esp32.cc \
  "select metadata capabilities using the metadata RAM setting" \
  "toit_heap_caps_flags_for_metadata());" \
  "toit_heap_caps_flags_for_heap());" \
  device_page_backend esp32
# The reserve for native code (#3462) left out: a page of internal memory
# is taken while it leaves less than the reserve free: "never take a page of
# internal memory that leaves less than the reserve free".
spawn device_mutant gc-pages-esp32-no-reserve device_page_backend src/os_esp32.cc \
  "never take a page of internal memory that leaves less than the reserve free" \
  "    if (free < size + SYSTEM_HEAP_RESERVE) return null;" \
  "    if (free < size) return null;" \
  device_page_backend esp32
# (mutation-check.sh --self-test only, RUN_PLANTED_MUTANT: a mutant of a
# comment, which changes nothing that the job compiles. The runner must
# refuse it, mutant_changes.)
[ -z "${RUN_PLANTED_MUTANT:-}" ] || spawn device_mutant planted-device-mutant-changes-nothing device_page_backend src/os_esp32.cc \
  "never take a page of internal memory that leaves less than the reserve free" \
  "// Inspired by pthread_cond_t impl on esp32-idf." \
  "// Inspired by the planted pthread_cond_t impl on esp32-idf." \
  device_page_backend esp32
# With the heap in external memory every page is refused, the allocator
# never called: "always request a page of external memory".
spawn device_mutant gc-pages-esp32-external-refused device_page_backend src/os_esp32.cc \
  "always request a page of external memory" \
  $'  HeapTagScope scope(ITERATE_CUSTOM_TAGS + TOIT_HEAP_MALLOC_TAG);\n  void* allocation = heap_caps_aligned_alloc(' \
  $'  if (use_spiram_for_heap()) return null;\n  HeapTagScope scope(ITERATE_CUSTOM_TAGS + TOIT_HEAP_MALLOC_TAG);\n  void* allocation = heap_caps_aligned_alloc(' \
  device_page_backend esp32

# ec618-thread-map (ESBMC): the interrupt mask guard restores the interrupt
# state before its closing barrier: "barrier inside masked section".
spawn device_mutant ec618-thread-map-barrier-late ec618_thread_map src/os_ec618.cc \
  "barrier inside masked section" \
  $'    __DMB();\n    __set_PRIMASK(mask_);' $'    __set_PRIMASK(mask_);\n    __DMB();' \
  ec618_thread_map
# Clearing a thread leaves the cache pointing at its emptied entry: "cache
# agrees with published map".
spawn device_mutant ec618-thread-map-stale-cache ec618_thread_map src/os_ec618.cc \
  "cache agrees with published map" \
  $'      if (cached_thread_entry == &thread_map[i]) cached_thread_entry = null;\n' "" \
  ec618_thread_map

# ec618-thread-spawn (ESBMC): the thread data is published to the Thread
# after the task is created (the new task may run first): "publish the
# thread data before the task may start".
spawn device_mutant ec618-thread-spawn-publish-late ec618_thread_spawn src/os_ec618.cc \
  "publish the thread data before the task may start" \
  $'  handle_ = void_cast(thread);\n\n  BaseType_t res = xTaskCreate(\n    ec618_thread_start,\n    name_,\n    static_cast<uint16_t>(stack_words),\n    this,\n    tskIDLE_PRIORITY + 1,\n    &thread->handle);\n' \
  $'  BaseType_t res = xTaskCreate(\n    ec618_thread_start,\n    name_,\n    static_cast<uint16_t>(stack_words),\n    this,\n    tskIDLE_PRIORITY + 1,\n    &thread->handle);\n  handle_ = void_cast(thread);\n' \
  ec618_thread_spawn
# The stack depth is passed in bytes, not in StackType_t words: "pass the
# exact representable frame-safe word count".
spawn device_mutant ec618-thread-spawn-depth-bytes ec618_thread_spawn src/os_ec618.cc \
  "pass the exact representable frame-safe word count" \
  "static_cast<uint16_t>(stack_words)," "static_cast<uint16_t>(stack_size)," \
  ec618_thread_spawn

# ec618-mailbox: draining stops before the last UART kind (break), which is
# never dispatched: "all prior and new retained events delivered".
spawn cpp_violation ec618-mailbox-uart-break ILP32 32 ec618_mailbox event_sources/mailbox_ec618.h \
  "all prior and new retained events delivered" \
  "kind <= Event::UART_KIND_BREAK; kind++" "kind < Event::UART_KIND_BREAK; kind++" \
  --unwind 11

# ec618-mailbox-race: a completion's pending bit is set before its
# generation is stored, so a take racing in between clears the bit and reads
# the previous generation, and the new one is never delivered: "the final
# generation survives a racing take" (the trace ESBMC finds; the defect can
# also break "a racing take delivers a published generation").
spawn cpp_violation ec618-mailbox-race-bit-first ILP32 32 ec618_mailbox_race event_sources/i2s_mailbox_ec618.h \
  "the final generation survives a racing take" \
  $'    generation_[id].store(generation, std::memory_order_release);\n    uint32_t bit = 1u << id;\n    return !(pending_.fetch_or(bit, std::memory_order_acq_rel) & bit);' \
  $'    uint32_t bit = 1u << id;\n    bool fresh = !(pending_.fetch_or(bit, std::memory_order_acq_rel) & bit);\n    generation_[id].store(generation, std::memory_order_release);\n    return fresh;'

# gc-esp32-heap-aggregation (ESBMC; ESP-IDF's heap_caps_get_info): the upper
# bound keeps the smaller of two heaps' highest addresses: "return the
# maximum reported upper bound across matching heaps".
spawn device_mutant gc-esp32-heap-aggregation-high-min esp32_heap_aggregation \
  third_party/esp-idf/components/heap/heap_caps.c \
  "return the maximum reported upper bound across matching heaps" \
  "if ((uintptr_t)info->highest_address < (uintptr_t)hinfo.highest_address) {" \
  "if ((uintptr_t)info->highest_address > (uintptr_t)hinfo.highest_address) {" \
  esp32_heap_aggregation
# A heap matches when it has any of the requested capabilities, not all:
# "query every matching live heap once".
spawn device_mutant gc-esp32-heap-aggregation-any-cap esp32_heap_aggregation \
  third_party/esp-idf/components/heap/heap_caps.c \
  "query every matching live heap once" \
  "return heap->heap != NULL && ((get_all_caps(heap) & caps) == caps);" \
  "return heap->heap != NULL && ((get_all_caps(heap) & caps) != 0);" \
  esp32_heap_aggregation

# The ESP32 heap range (ESBMC, one harness, one family per chip and RAM
# mode; os_esp32.cc's get_heap_memory_range). Each family gets a defect of
# its own configuration:
# - CHIP-internal: the P4's reservation of the L2 cache's top of DRAM applied
#   to CHIP's fallback range ("-l2-reserved"); on the P4 itself the
#   reservation dropped ("-l2-unreserved"): "return the exact selected range
#   with any fallback cache reservation excluded".
for target in esp32 esp32c3 esp32c6 esp32s2 esp32s3; do
  spawn device_mutant "gc-heap-range-$target-internal-l2-reserved" esp32_heap_range src/os_esp32.cc \
    "return the exact selected range with any fallback cache reservation excluded" \
    "#ifdef CONFIG_IDF_TARGET_ESP32P4" \
    "#if defined(CONFIG_IDF_TARGET_ESP32P4) || defined(CONFIG_IDF_TARGET_${target^^})" \
    esp32_heap_range "$target" internal
done
spawn device_mutant gc-heap-range-esp32p4-internal-l2-unreserved esp32_heap_range src/os_esp32.cc \
  "return the exact selected range with any fallback cache reservation excluded" \
  "range.size = SOC_DRAM_HIGH - CONFIG_CACHE_L2_CACHE_SIZE - SOC_DRAM_LOW;" \
  "range.size = SOC_DRAM_HIGH - SOC_DRAM_LOW;" \
  esp32_heap_range esp32p4 internal
# - CHIP-spiram: the ESP32's chip-revision check for external RAM applied to
#   CHIP: "apply the chip revision check when required".
for target in esp32c3 esp32c6 esp32p4 esp32s2 esp32s3; do
  spawn device_mutant "gc-heap-range-$target-spiram-revision-check" esp32_heap_range src/os_esp32.cc \
    "apply the chip revision check when required" \
    "#if defined(CONFIG_IDF_TARGET_ESP32) && !defined(CONFIG_SPIRAM_CACHE_WORKAROUND)" \
    "#if (defined(CONFIG_IDF_TARGET_ESP32) || defined(CONFIG_IDF_TARGET_${target^^})) && !defined(CONFIG_SPIRAM_CACHE_WORKAROUND)" \
    esp32_heap_range "$target" spiram
done
# - esp32-spiram: the revision threshold in major revisions, not in
#   hundredths (v1.0 to v2.x pass): "use the probe bounds or obtain internal
#   bounds" (the first property the wrong selection breaks).
spawn device_mutant gc-heap-range-esp32-spiram-revision-unit esp32_heap_range src/os_esp32.cc \
  "use the probe bounds or obtain internal bounds" \
  "if (cpu_revision < 300) {" "if (cpu_revision < 3) {" \
  esp32_heap_range esp32 spiram
# - esp32-workaround: the revision check also with the cache workaround
#   configured: "apply the chip revision check when required".
spawn device_mutant gc-heap-range-esp32-workaround-revision-check esp32_heap_range src/os_esp32.cc \
  "apply the chip revision check when required" \
  "#if defined(CONFIG_IDF_TARGET_ESP32) && !defined(CONFIG_SPIRAM_CACHE_WORKAROUND)" \
  "#if defined(CONFIG_IDF_TARGET_ESP32)" \
  esp32_heap_range esp32 workaround
