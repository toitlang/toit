# Copyright (C) 2026 Toit contributors.
#
# The page half of a whole-heap collection by the proved collector (CMake/
# Kconfig TOIT_SANDBOX_RUST_GC; H-GC-R of docs/sandbox-guarantee.md, the
# assumption sandbox_gc_verdicts): TwoSpaceHeap::collect in the copying mode
# and SandboxRustCollector::collect (src/sandbox_gc.cc), the tables they
# build for the collector and the page list they rebuild from its result;
# the harness ../harness/gc_rebuild.cc; the extraction, the jobs and the
# mutants in this one file (sourced by run.sh with the other areas: every
# helper is defined). The functions under test are extracted from src/ (or
# the mutant's copy) into the job's own directory (gc_rebuild_inc), as the
# heap-quota families do.
# Families (a heap of exactly CXXV_NF pages, any of CXXV_NP slots in any
# order, CXXV_NR roots, CXXV_NN finalizer nodes of which CXXV_NCB callback
# nodes; the counts are constants: with symbolic counts the glue's table
# offsets are symbolic and ESBMC 8.6 ran out of memory; the unwinding bound
# is the largest loop's count plus 2):
#   gc-rebuild-empty  a heap without pages (the first page: the fresh page or
#                   the skip);
#   gc-rebuild        one page, 1 root, 1 VM node;
#   gc-rebuild-two    two pages, 1 root, 1 VM node: the order, the pages
#                   freed, the spare page.
# Each mutant is a minimal defect of src/sandbox_gc.cc that must violate
# exactly the named property (the harness checks the groups in the order
# table, results, pages, window, accounting; failure where it happens).

GC_REBUILD_CONFIG=(-DTOIT_SANDBOX_COPYING_HEAP -DTOIT_SANDBOX_RUST_GC)
GC_REBUILD_EMPTY=("${GC_REBUILD_CONFIG[@]}" -DCXXV_NF=0 -DCXXV_NP=1 -DCXXV_NR=1 -DCXXV_NN=1 -DCXXV_NCB=0 --unwind 3)
GC_REBUILD=("${GC_REBUILD_CONFIG[@]}" -DCXXV_NF=1 -DCXXV_NP=1 -DCXXV_NR=1 -DCXXV_NN=1 -DCXXV_NCB=0 --unwind 3)
GC_REBUILD_TWO=("${GC_REBUILD_CONFIG[@]}" -DCXXV_NF=2 -DCXXV_NP=2 -DCXXV_NR=1 -DCXXV_NN=1 -DCXXV_NCB=0 --unwind 4)
# The sweep mode (CMake TOIT_SANDBOX_RUST_GC_SWEEP, hosts only; the PROPOSED
# assumption sandbox_gc_sweep_verdicts, S1-S6, verified/gc/SWEEP.md section 6):
# the same harness with the policy (TwoSpaceHeap::rust_sweep_decide, real
# code: either entry may be called) and, after a sweep, the page list from
# any new tops, 0 among them in any position (SandboxRustCollector::
# apply_sweep, real code; the harness's check_sweep):
#   gc-rebuild-sweep        one page (its top 0 or not);
#   gc-rebuild-sweep-two    two pages: the page of top 0 kept or freed, the
#                           spare page;
#   gc-rebuild-sweep-three  three pages: a page of top 0 between two kept.
GC_REBUILD_SWEEP_CONFIG=("${GC_REBUILD_CONFIG[@]}" -DTOIT_SANDBOX_RUST_GC_SWEEP)
GC_REBUILD_SWEEP=("${GC_REBUILD_SWEEP_CONFIG[@]}" -DCXXV_NF=1 -DCXXV_NP=1 -DCXXV_NR=1 -DCXXV_NN=1 -DCXXV_NCB=0 --unwind 3)
GC_REBUILD_SWEEP_TWO=("${GC_REBUILD_SWEEP_CONFIG[@]}" -DCXXV_NF=2 -DCXXV_NP=2 -DCXXV_NR=1 -DCXXV_NN=1 -DCXXV_NCB=0 --unwind 4)
GC_REBUILD_SWEEP_THREE=("${GC_REBUILD_SWEEP_CONFIG[@]}" -DCXXV_NF=3 -DCXXV_NP=3 -DCXXV_NR=1 -DCXXV_NN=1 -DCXXV_NCB=0 --unwind 5)

# gc_rebuild_inc SRC INC: the functions under test, from SRC (src/ or a
# mutant's copy) into INC/gc_rebuild.inc, each found exactly once.
gc_rebuild_inc() {
  local src="$1" inc="$2"
  mkdir -p "$inc" || return 1
  {
    # The space (object_memory*.cc): its constructors, flush and size.
    awk '/^Space::Space\(/ { ctor=1; found++ }
         ctor { print; if (/\{\}$/) ctor=0; next }
         /^SemiSpace::SemiSpace\(|^void SemiSpace::flush\(\) \{$/ { active=1; found++ }
         active { print }
         active && /^}$/ { active=0 }
         END { if (found != 3 || active || ctor) exit 1 }' "$src/third_party/dartino/object_memory_copying.cc" &&
    awk '/^uword Space::size\(\) const \{$/ { active=1; found++ }
         active { print }
         active && /^}$/ { active=0 }
         END { if (found != 1 || active) exit 1 }' "$src/third_party/dartino/object_memory.cc" &&
    awk '/^OldSpace::OldSpace\(/ { ctor=1; found++ }
         ctor { print; if (/\{\}$/) ctor=0; next }
         /^uword OldSpace::used\(\) const \{.*}$/ { print; found++ }
         END { if (found != 2 || ctor) exit 1 }' "$src/third_party/dartino/object_memory_mark_sweep.cc" &&
    awk '/^Process\* TwoSpaceHeap::process\(\) \{$/ { active=1; found++ }
         active { print }
         active && /^}$/ { active=0 }
         END { if (found != 1 || active) exit 1 }' "$src/third_party/dartino/two_space_heap.cc" &&
    # The glue (sandbox_gc.cc): the entry's declaration, the table size, the
    # counters with rust_gc_kind and atomic_max, the table failure knob's
    # use, the table reservation, the collector class, the diagnostics'
    # reasons, the collection, the window cut and TwoSpaceHeap::collect.
    awk '/^extern "C" uword toit_gc_collect_inplace\(/ { decl=1; found++ }
         decl { print; if (/\);$/) decl=0; next }
         /^static std::atomic<uint32> rust_gc_collections\{0\};$/ { block=1; found++ }
         block && /^static bool atomic_max\(/ { inmax=1 }
         block { print; if (inmax && /^}$/) { block=0; inmax=0 }; next }
         /^#if !defined\(TOIT_FREERTOS\) \|\| \(defined\(CONFIG_TOIT_HEARTBEAT_S\)/ { why=1; found++ }
         why && /^static void rust_gc_why_add\(/ { inwhy=1 }
         why { print; if (inwhy && /^}$/) { why=0; inwhy=0 }; next }
         /^class SandboxRustCollector \{$/ { cls=1; found++ }
         cls { print; if (/^};$/) cls=0; next }
         /^static uword rust_gc_words\(|^static bool rust_gc_table_drop\(|^static bool rust_gc_table_fail_now\(|^bool TwoSpaceHeap::rust_gc_reserve\(|^void SandboxRustCollector::collect\(\) \{$|^void TwoSpaceHeap::copying_cut_window\(\) \{$|^GcType TwoSpaceHeap::collect\(bool try_hard\) \{$/ { active=1; found++ }
         active { print }
         active && /^}$/ { active=0 }
         END { if (found != 11 || active || decl || block || why || cls) exit 1 }' "$src/sandbox_gc.cc"
  } > "$inc/gc_rebuild.inc" &&
  {
    # The sweep mode's functions (CMake TOIT_SANDBOX_RUST_GC_SWEEP, hosts):
    # the policy's reasons, the policy and the page list after a sweep; inside
    # the configuration's #ifdef, so empty for the other jobs.
    echo "#ifdef TOIT_SANDBOX_RUST_GC_SWEEP"
    awk '/^enum RustSweepReason \{$/ { en=1; found++ }
         en { print; if (/^};$/) en=0; next }
         /^bool TwoSpaceHeap::rust_sweep_decide\(|^void SandboxRustCollector::apply_sweep\(/ { active=1; found++ }
         active { print }
         active && /^}$/ { active=0 }
         END { if (found != 3 || active || en) exit 1 }' "$src/sandbox_gc.cc" &&
    echo "#endif"
  } > "$inc/gc_rebuild_sweep.inc"
}
# gc_rebuild_job JOB ABI BITS [OPTIONS...]: the extraction into the job's own
# directory, then the job.
gc_rebuild_job() {
  local job="$1" abi="$2" bits="$3" name="$1/$2"
  shift 3
  filtered_out "${name%%/*}" "${name#*/}" && return 0
  local inc="$ACXX_WORK/$job-$(abi_tag "$abi" "$bits")"
  rm -rf "$inc"
  gc_rebuild_inc "${CXXV_SRC:-$REPO_ROOT/src}" "$inc" || { echo "FAIL  $name: the functions under test are not found once each"; return 1; }
  cpp_equivalence "$job" "$abi" "$bits" gc_rebuild "-I$inc" "$@"
}
# gc_rebuild_mutant NAME ABI BITS OPTIONS-ARRAY PROPERTY FROM TO: a mutant of
# src/sandbox_gc.cc run with the family's options (the array's name).
gc_rebuild_mutant() {
  local name="$1" abi="$2" bits="$3" property="$5" from="$6" to="$7"
  local -n gc_rebuild_options="$4"
  mc_select "$name/$abi" || return 0
  local inc="$ACXX_WORK/$name-$(abi_tag "$abi" "$bits")"
  rm -rf "$inc"
  MUTANT_PREPARE="gc_rebuild_inc {SRC} $inc" spawn cpp_violation "$name" "$abi" "$bits" gc_rebuild sandbox_gc.cc \
    "$property" "$from" "$to" "-I$inc" "${gc_rebuild_options[@]}"
}

for abi in LP64:64 ILP32:32; do
  a="${abi%:*}" b="${abi#*:}"
  spawn gc_rebuild_job gc-rebuild-empty "$a" "$b" "${GC_REBUILD_EMPTY[@]}"
  spawn gc_rebuild_job gc-rebuild "$a" "$b" "${GC_REBUILD[@]}"
  spawn gc_rebuild_job gc-rebuild-two "$a" "$b" "${GC_REBUILD_TWO[@]}"
  # window: the allocation page not reset after the collection (a stale
  # current page; each family with pages, both word sizes).
  for family in gc-rebuild:GC_REBUILD gc-rebuild-two:GC_REBUILD_TWO; do
    gc_rebuild_mutant "${family%%:*}-window" "$a" "$b" "${family#*:}" \
      "window: the allocation page is the last kept page" \
      "        copying_current_ = null;
        rust_tail_chunk_ = rust_gc_reuse_tail()" \
      "        rust_tail_chunk_ = rust_gc_reuse_tail()"
  done
  # failure: the first page of a heap without pages left without its
  # sentinel.
  gc_rebuild_mutant gc-rebuild-empty-sentinel "$a" "$b" GC_REBUILD_EMPTY \
    "failure: a heap without pages gets one fresh page, the window at its start" \
    "    space_->limit_ = chunk->end();
    write_sentinel_at(space_->top_);
    tn_ = 1;" \
    "    space_->limit_ = chunk->end();
    tn_ = 1;"
done

# The other groups: one mutant each, ILP32 (the faster width).
# results: the roots not written back.
# (The compacting branch's write-back, with its comment: the sweep branch
# has the same line, indented further, which the line alone also matches.)
gc_rebuild_mutant gc-rebuild-roots ILP32 32 GC_REBUILD \
  "results: every root slot holds the value the collector wrote at its position" \
  "  // acted on (TRUSTED.md section 10, \"after the call\").
  for (word i = 0; i < nroots; i++) *slots[i] = reinterpret_cast<Object*>(values[i]);
" "  // acted on (TRUSTED.md section 10, \"after the call\").
"
# accounting: the allocation page's bytes counted as closed too.
gc_rebuild_mutant gc-rebuild-closed ILP32 32 GC_REBUILD \
  "accounting: the used bytes are the live bytes" \
  "    if (i + 1 < tn_) closed += tused[i] << WORD_SHIFT;" \
  "    closed += tused[i] << WORD_SHIFT;"
# failure: a collection skipped for want of tables without reporting it.
gc_rebuild_mutant gc-rebuild-skip ILP32 32 GC_REBUILD \
  "failure: a collection without its tables changes nothing and reports the failure" \
  "    rust_gc_tab_skipped[kind].fetch_add(1, std::memory_order_relaxed);
    heap_->report_malloc_failed();" \
  "    rust_gc_tab_skipped[kind].fetch_add(1, std::memory_order_relaxed);"
# table: the pages sorted in descending address order.
gc_rebuild_mutant gc-rebuild-two-order ILP32 32 GC_REBUILD_TWO \
  "table: the pages in address order, disjoint" \
  "    while (j > 0 && chunks[j - 1]->start() > chunk->start()) {" \
  "    while (j > 0 && chunks[j - 1]->start() < chunk->start()) {"
# pages: the spare page freed although kept on the list's place.
gc_rebuild_mutant gc-rebuild-two-spare ILP32 32 GC_REBUILD_TWO \
  "pages: the list is the first tn pages in table order, then the spare page" \
  "    if (i < tn_ || (spare && i == tn_)) {" \
  "    if (i < tn_) {"
# The ESP32 configuration (model-check-jobs.sh: device_esp32 gc-rebuild): the
# window mutant there too.
GC_REBUILD_ESP32=("${GC_REBUILD[@]}" "${ESP32_CONFIG[@]}")
gc_rebuild_mutant gc-rebuild-window ILP32-esp32 32 GC_REBUILD_ESP32 \
  "window: the allocation page is the last kept page" \
  "        copying_current_ = null;
        rust_tail_chunk_ = rust_gc_reuse_tail()" \
  "        rust_tail_chunk_ = rust_gc_reuse_tail()"
# The other families' ESP32 jobs (device_esp32 gc-rebuild-empty,
# gc-rebuild-two): a mutant each there.
GC_REBUILD_EMPTY_ESP32=("${GC_REBUILD_EMPTY[@]}" "${ESP32_CONFIG[@]}")
gc_rebuild_mutant gc-rebuild-empty-sentinel ILP32-esp32 32 GC_REBUILD_EMPTY_ESP32 \
  "failure: a heap without pages gets one fresh page, the window at its start" \
  "    space_->limit_ = chunk->end();
    write_sentinel_at(space_->top_);
    tn_ = 1;" \
  "    space_->limit_ = chunk->end();
    tn_ = 1;"
GC_REBUILD_TWO_ESP32=("${GC_REBUILD_TWO[@]}" "${ESP32_CONFIG[@]}")
gc_rebuild_mutant gc-rebuild-two-window ILP32-esp32 32 GC_REBUILD_TWO_ESP32 \
  "window: the allocation page is the last kept page" \
  "        copying_current_ = null;
        rust_tail_chunk_ = rust_gc_reuse_tail()" \
  "        rust_tail_chunk_ = rust_gc_reuse_tail()"

# The sweep mode (hosts only). The jobs: one page in the fast tier at
# ILP32; LP64, two and three pages in the slow tier (model-check-jobs.sh).
for abi in LP64:64 ILP32:32; do
  a="${abi%:*}" b="${abi#*:}"
  spawn gc_rebuild_job gc-rebuild-sweep "$a" "$b" "${GC_REBUILD_SWEEP[@]}"
  spawn gc_rebuild_job gc-rebuild-sweep-two "$a" "$b" "${GC_REBUILD_SWEEP_TWO[@]}"
  spawn gc_rebuild_job gc-rebuild-sweep-three "$a" "$b" "${GC_REBUILD_SWEEP_THREE[@]}"
done
# One mutant per group, ILP32, on one page where one page shows it.
# window: without a page of top 0 kept, the allocation window at the last
# kept page's start (below its top: over its live objects and fillers).
gc_rebuild_mutant gc-rebuild-sweep-window ILP32 32 GC_REBUILD_SWEEP \
  "window: the top at the kept page of top 0's start, else at the last kept page's new top; the limit in that page" \
  "    space_->top_ = chunks[last]->start() + (tused[last] << WORD_SHIFT);
    space_->limit_ = chunks[last]->end();
  }
  tn_ = kept + (spare ? 1 : 0);" \
  "    space_->top_ = chunks[last]->start();
    space_->limit_ = chunks[last]->end();
  }
  tn_ = kept + (spare ? 1 : 0);"
# accounting: the waste not recorded (the used bytes then count the fillers).
gc_rebuild_mutant gc-rebuild-sweep-waste ILP32 32 GC_REBUILD_SWEEP \
  "accounting: the used bytes are the live bytes" \
  "  heap_->copying_waste_ = waste_bytes_;
" ""
# pages: a page with a live object of one word dropped from the list.
gc_rebuild_mutant gc-rebuild-sweep-keep ILP32 32 GC_REBUILD_SWEEP \
  "pages: the list is the pages with a non-zero top in table order, then the first of top 0 if kept" \
  "    GcMetadata::clear_mark_bits_for_chunk(chunks[i]);
    if (tused[i] != 0) {" \
  "    GcMetadata::clear_mark_bits_for_chunk(chunks[i]);
    if (tused[i] > 1) {"
# pages: no sentinel at a kept page's top.
gc_rebuild_mutant gc-rebuild-sweep-sentinel ILP32 32 GC_REBUILD_SWEEP \
  "pages: a sentinel at each kept page's new top, and at the start of the page of top 0 kept" \
  "      write_sentinel_at(chunks[i]->start() + (tused[i] << WORD_SHIFT));
      kept++;" \
  "      kept++;"
# failure: live words above the tops' sum accepted.
gc_rebuild_mutant gc-rebuild-sweep-live ILP32 32 GC_REBUILD_SWEEP \
  "failure: the VM stops when the live words exceed the tops' sum" \
  "  if (live_words > top_words) FATAL(" \
  "  if (false) FATAL("
# policy: a collection that tries hard sweeps.
gc_rebuild_mutant gc-rebuild-sweep-hard ILP32 32 GC_REBUILD_SWEEP \
  "policy: a collection that tries hard, is for another process or is at a bound (floor, growth mark, refused page or allocation, quota) compacts" \
  "  if (try_hard) {
    reason = SWEEP_HARD;" \
  "  if (false) {
    reason = SWEEP_HARD;"
# pages (two pages): the kept page of top 0 freed as well.
gc_rebuild_mutant gc-rebuild-sweep-two-spare ILP32 32 GC_REBUILD_SWEEP_TWO \
  "pages: every other page freed exactly once, no kept page" \
  "    } else if (!(spare && i == first_free)) {" \
  "    } else {"
# results: the sweep branch's own write-back of the roots left out (the
# compacting branch's mutant gc-rebuild-roots does not run this loop).
gc_rebuild_mutant gc-rebuild-sweep-roots ILP32 32 GC_REBUILD_SWEEP \
  "results: every root slot holds the value the collector wrote at its position" \
  "    for (word i = 0; i < nroots; i++) *slots[i] = reinterpret_cast<Object*>(values[i]);
    roots->rust_gc_apply_verdicts(nodes, external);
    apply_sweep(" \
  "    roots->rust_gc_apply_verdicts(nodes, external);
    apply_sweep("
