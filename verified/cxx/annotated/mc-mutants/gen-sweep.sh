# Copyright (C) 2026 Toit contributors.
#
# The combined modes' handover (CMake TOIT_SANDBOX_RUST_GC_GEN with
# TOIT_SANDBOX_RUST_GC_SWEEP, and with TOIT_SANDBOX_RUST_GC_EVACUATE; hosts
# only; verified/gc/GENSWEEP.md 7.1 clauses 3 and 5, in force since
# 2026-12-19 as part of T2 and SWEEP.md 6.1 / EVACUATE.md 9.8; the job
# variants of GENSWEEP.md 7.2; docs/sandbox-guarantee.md 2.8, list item
# (c)): after a sweep or an evacuation, SandboxRustCollector::apply_sweep's
# generational block and TwoSpaceHeap::rust_gen_after_full hand the pages
# with a non-zero new top over as the old pages. The harness is
# ../harness/gc_rebuild_gen.cc: gc_rebuild.cc whole and unchanged (its
# properties, stubs and set-up), with generations compiled in and the group
# `handover` of its own. The functions under test are those of
# gc-rebuild.sh's extraction (gc_rebuild_inc, which this file reuses: it is
# sourced before this one) and the generational glue the collection calls
# (TwoSpaceHeap::rust_gen_after_full, rust_gen_active,
# rust_gen_minor_allowed, rust_gen_take_test_skip, rust_gen_old_reserve,
# rust_gen_fresh_page), extracted from src/sandbox_gc.cc (gen_sweep_inc).
# Families (hosts' widths only, as the build option: LP64 and ILP32; the
# two-page and evacuation families ILP32 only):
#   gen-glue-full-sweep         the glue alone (../harness/gen_sweep_glue.cc,
#                               extraction gen_sweep_glue_inc): apply_sweep
#                               and rust_gen_after_full on a sweep's result,
#                               three pages, every position of a page of top
#                               0 (GENSWEEP.md 7.2's gen-glue-full with the
#                               sweep's page list); fast tier;
# the VM's TwoSpaceHeap::collect (../harness/gc_rebuild_gen.cc; the counts
# as gc-rebuild.sh's; slow tier, model-check-jobs.sh):
#   gc-rebuild-gen-empty        no page yet: the heap's first page;
#   gc-rebuild-gen-sweep        one page: kept with its top or of top 0 (the
#                               page the heap keeps), any generational state
#                               before (generations on or off, any records,
#                               a full collection owed or not, the test
#                               knob's skip);
#   gc-rebuild-gen-sweep-two    two pages: a page of top 0 before the kept
#                               one (the kept pages not a prefix of the
#                               table: apply_sweep's compaction of the
#                               tables, gen_kept()), the spare page after
#                               the old pages;
#   gc-rebuild-gen-evac         one page, no free slot (CXXV_EVAC_ONLY, as
#                               gc-rebuild-evac);
#   gc-rebuild-gen-evac-target  one page and a target page: the evacuated
#                               page of top 0 before the kept target, or a
#                               target page left empty as the spare page.
# Mutants: each a minimal defect of src/sandbox_gc.cc that must violate
# exactly the named property of the group `handover`.

GEN_SWEEP_CONFIG=("${GC_REBUILD_SWEEP_CONFIG[@]}" -DTOIT_SANDBOX_RUST_GC_GEN)
GEN_EMPTY=("${GEN_SWEEP_CONFIG[@]}" -DCXXV_NF=0 -DCXXV_NP=1 -DCXXV_NR=1 -DCXXV_NN=1 -DCXXV_NCB=0 --unwind 3)
GEN_SWEEP=("${GEN_SWEEP_CONFIG[@]}" -DCXXV_NF=1 -DCXXV_NP=1 -DCXXV_NR=1 -DCXXV_NN=1 -DCXXV_NCB=0 --unwind 3)
GEN_SWEEP_TWO=("${GEN_SWEEP_CONFIG[@]}" -DCXXV_NF=2 -DCXXV_NP=2 -DCXXV_NR=1 -DCXXV_NN=1 -DCXXV_NCB=0 --unwind 4)
GEN_EVAC_CONFIG=("${GC_REBUILD_EVAC_CONFIG[@]}" -DTOIT_SANDBOX_RUST_GC_GEN)
GEN_EVAC=("${GEN_EVAC_CONFIG[@]}" -DCXXV_NF=1 -DCXXV_NP=1 -DCXXV_NR=1 -DCXXV_NN=1 -DCXXV_NCB=0 --unwind 3)
GEN_EVAC_TARGET=("${GEN_EVAC_CONFIG[@]}" -DCXXV_NF=1 -DCXXV_NP=2 -DCXXV_NR=1 -DCXXV_NN=1 -DCXXV_NCB=0 --unwind 4)
GEN_FULL_SWEEP=("${GEN_SWEEP_CONFIG[@]}" -DCXXV_NF=3 --unwind 5)

# gen_sweep_inc SRC INC: gc_rebuild_inc's extraction, then (a) the VM's
# TwoSpaceHeap::collect renamed TwoSpaceHeap::collect_old_space (a member
# the header declares and no extracted function calls: the harness's
# TwoSpaceHeap::collect sets up the generational state, calls it and checks
# the handover), (b) before the collection (in gc_rebuild_reasons.inc) the
# reasons of a full collection with generations (the enum of
# src/sandbox_gc.cc) and the declarations of the knobs the harness defines,
# (c) after it the generational glue the collection calls, each found once.
# Two names renamed in the extracted text (as gc_rebuild_inc renames the
# line word's load): the trace flag Flags::tracegc (printf diagnostics) to
# cxxv_tracegc, false; and in rust_gen_after_full the hosts' verify mode
# gc_verify_enabled() (TOIT_SANDBOX_GC_VERIFY, a test mode whose checks only
# stop the VM; the evacuation's add_targets keeps gc_rebuild.cc's stub) to
# cxxv_gen_verify(), false (gen-glue's stub too).
# The statistics counter rust_gen_full_why_[gen_why] (diagnostics; a member
# array of the heap written at a symbolic index, which ESBMC turns into an
# update of the whole heap object, its vtable pointers included: 422 s of
# symbolic execution and out of memory at 24 GB for gc-rebuild-gen-empty,
# 2026-12-23) goes to an array of its own of the same length,
# cxxv_gen_full_why (the harness compares the lengths; the index is still
# checked against them).
gen_sweep_inc() {
  local src="$1" inc="$2"
  gc_rebuild_inc "$src" "$inc" || return 1
  awk '/^GcType TwoSpaceHeap::collect\(bool try_hard\) \{$/ { sub(/::collect\(/, "::collect_old_space("); found++ }
       { tr += gsub(/Flags::tracegc/, "cxxv_tracegc")
         why += gsub(/rust_gen_full_why_\[gen_why\]/, "cxxv_gen_full_why[gen_why]"); print }
       END { if (found != 1 || tr < 2 || why != 1) exit 1 }' "$inc/gc_rebuild.inc" > "$inc/gc_rebuild.inc.new" &&
  mv "$inc/gc_rebuild.inc.new" "$inc/gc_rebuild.inc" &&
  {
    echo "#ifdef TOIT_SANDBOX_RUST_GC_GEN"
    awk '/^enum \{$/ { start=NR; buf="" }
         start { buf = buf $0 "\n" }
         start && /^};$/ { if (buf ~ /RUST_GEN_WHY_OFF/) { printf "%s", buf; found++ }; start=0 }
         END { if (found != 1) exit 1 }' "$src/sandbox_gc.cc" &&
    echo "static uword rust_gen_min_old_bytes();"
    echo "static word rust_gen_freed_pct();"
    echo "static bool rust_gen_full_every_due();"
    echo "static bool rust_gen_tail_skip_mode();"
    echo "static bool rust_sweep_waste_tails();"
    echo "static bool rust_sweep_tails_counted(Process* owner);"
    echo "static const bool cxxv_tracegc = false;"
    echo "static uword cxxv_gen_full_why[7];"
    echo "static bool cxxv_gen_verify() { return false; }"
    echo "#endif"
  } >> "$inc/gc_rebuild_reasons.inc" &&
  {
    echo "#ifdef TOIT_SANDBOX_RUST_GC_GEN"
    awk '/^bool TwoSpaceHeap::rust_gen_active\(|^bool TwoSpaceHeap::rust_gen_minor_allowed\(|^bool TwoSpaceHeap::rust_gen_take_test_skip\(|^bool TwoSpaceHeap::rust_gen_old_reserve\(|^void TwoSpaceHeap::rust_gen_fresh_page\(|^void TwoSpaceHeap::rust_gen_after_full\(/ { active=1; found++ }
         active { vf += gsub(/gc_verify_enabled\(\)/, "cxxv_gen_verify()"); print }
         active && /^}$/ { active=0 }
         END { if (found != 6 || vf != 1 || active) exit 1 }' "$src/sandbox_gc.cc" &&
    echo "#endif"
  } >> "$inc/gc_rebuild.inc"
}
# gen_sweep_glue_inc SRC INC: the functions under test of gen-glue-full-sweep
# (../harness/gen_sweep_glue.cc), each found once, into
# INC/gen_sweep_glue.inc: the class SandboxRustCollector,
# SandboxRustCollector::apply_sweep, and TwoSpaceHeap::{rust_gen_active,
# rust_gen_minor_allowed, rust_gen_old_reserve, rust_gen_fresh_page,
# rust_gen_after_full} (the verify mode renamed as in gen_sweep_inc).
gen_sweep_glue_inc() {
  local src="$1" inc="$2"
  mkdir -p "$inc" &&
  awk '/^class SandboxRustCollector \{$/ { cls=1; found++ }
       cls { print; if (/^};$/) cls=0; next }
       /^void SandboxRustCollector::apply_sweep\(|^bool TwoSpaceHeap::rust_gen_active\(|^bool TwoSpaceHeap::rust_gen_minor_allowed\(|^bool TwoSpaceHeap::rust_gen_old_reserve\(|^void TwoSpaceHeap::rust_gen_fresh_page\(|^void TwoSpaceHeap::rust_gen_after_full\(/ { active=1; found++ }
       active { vf += gsub(/gc_verify_enabled\(\)/, "cxxv_gen_verify()"); print }
       active && /^}$/ { active=0 }
       END { if (found != 7 || vf != 1 || active || cls) exit 1 }' "$src/sandbox_gc.cc" > "$inc/gen_sweep_glue.inc"
}
# gen_sweep_job JOB ABI BITS HARNESS EXTRACTION [OPTIONS...]: the extraction
# into the job's own directory, then the job.
gen_sweep_job() {
  local job="$1" abi="$2" bits="$3" harness="$4" extraction="$5" name="$1/$2"
  shift 5
  filtered_out "${name%%/*}" "${name#*/}" && return 0
  local inc="$ACXX_WORK/$job-$(abi_tag "$abi" "$bits")"
  rm -rf "$inc"
  "$extraction" "${CXXV_SRC:-$REPO_ROOT/src}" "$inc" || { echo "FAIL  $name: the functions under test are not found once each"; return 1; }
  cpp_equivalence "$job" "$abi" "$bits" "$harness" "-I$inc" "$@"
}
# gen_sweep_mutant NAME ABI BITS HARNESS EXTRACTION PROPERTY FROM TO
# [OPTIONS...]: a mutant of src/sandbox_gc.cc run with its family's options.
gen_sweep_mutant() {
  local name="$1" abi="$2" bits="$3" harness="$4" extraction="$5" property="$6" from="$7" to="$8"
  shift 8
  mc_select "$name/$abi" || return 0
  local inc="$ACXX_WORK/$name-$(abi_tag "$abi" "$bits")"
  rm -rf "$inc"
  MUTANT_PREPARE="$extraction {SRC} $inc" cpp_violation "$name" "$abi" "$bits" "$harness" sandbox_gc.cc \
    "$property" "$from" "$to" "-I$inc" "$@"
}

GEN_REBUILD=(gc_rebuild_gen gen_sweep_inc)
GEN_GLUE=(gen_sweep_glue gen_sweep_glue_inc)
P_OLD="handover: the old pages are the pages with a non-zero new top in table order with their new tops"
P_CARDS="handover: the card bytes cleared are the old pages' and, with generations active, the kept page of top 0's"
P_TAIL="handover: with generations active no current page and no reopenable tail"
P_YOUNG="handover: with generations active the kept page of top 0 is the young space, the window from its start"
P_CLOSED="handover: with generations active and no kept page of top 0 the window is closed at the last old page's top"
P_PAYS="handover: a full collection that ran pays the one owed"
P_ROOM="handover: without room for the records generations go off"
for abi in LP64:64 ILP32:32; do
  a="${abi%:*}" b="${abi#*:}"
  spawn gen_sweep_job gen-glue-full-sweep "$a" "$b" "${GEN_GLUE[@]}" "${GEN_FULL_SWEEP[@]}"
  spawn gen_sweep_job gc-rebuild-gen-empty "$a" "$b" "${GEN_REBUILD[@]}" "${GEN_EMPTY[@]}"
  spawn gen_sweep_job gc-rebuild-gen-sweep "$a" "$b" "${GEN_REBUILD[@]}" "${GEN_SWEEP[@]}"
  # The glue alone, three pages (the property each kills): the tables'
  # compaction that moves the new tops but not the pages (old pages: a kept
  # page after a page of top 0); gen_kept() the tables' kept pages with the
  # page of top 0 (tn_: old pages); the old pages' cards not cleared, the
  # kept page of top 0's not cleared (cards); the reopenable tail the
  # collection named left (no tail); the kept page of top 0 not counted as
  # a page taken (young space); the window left open over the last old
  # page's tail (closed window); a full collection that ran leaves the one
  # owed (pays); the records' room refused but their count kept (no room);
  # the spare page put first in the tables (page list).
  m=(spawn gen_sweep_mutant)
  "${m[@]}" gen-glue-full-sweep-unmoved "$a" "$b" "${GEN_GLUE[@]}" "$P_OLD" \
    $'      chunks[j] = chunks[i];\n      tused[j] = tused[i];' "      tused[j] = tused[i];" "${GEN_FULL_SWEEP[@]}"
  "${m[@]}" gen-glue-full-sweep-kept-tn "$a" "$b" "${GEN_GLUE[@]}" "$P_OLD" \
    "    if (sweep_) return kept_pages_;" "" "${GEN_FULL_SWEEP[@]}"
  "${m[@]}" gen-glue-full-sweep-cards "$a" "$b" "${GEN_GLUE[@]}" "$P_CARDS" \
    "    rust_gen_clear_cards(chunks[i], false);" "" "${GEN_FULL_SWEEP[@]}"
  "${m[@]}" gen-glue-full-sweep-young-cards "$a" "$b" "${GEN_GLUE[@]}" "$P_CARDS" \
    $'    rust_gen_clear_cards(chunks[tn], false);\n    copying_pages_since_gc_ = 1;' "    copying_pages_since_gc_ = 1;" "${GEN_FULL_SWEEP[@]}"
  "${m[@]}" gen-glue-full-sweep-tail "$a" "$b" "${GEN_GLUE[@]}" "$P_TAIL" \
    "  rust_tail_chunk_ = null;  // No allocation into the tail of a kept page." "" "${GEN_FULL_SWEEP[@]}"
  "${m[@]}" gen-glue-full-sweep-young "$a" "$b" "${GEN_GLUE[@]}" "$P_YOUNG" \
    $'    rust_gen_clear_cards(chunks[tn], false);\n    copying_pages_since_gc_ = 1;' \
    $'    rust_gen_clear_cards(chunks[tn], false);\n    copying_pages_since_gc_ = 0;' "${GEN_FULL_SWEEP[@]}"
  "${m[@]}" gen-glue-full-sweep-open "$a" "$b" "${GEN_GLUE[@]}" "$P_CLOSED" \
    "    semi_space_.limit_ = top;" "    semi_space_.limit_ = rust_gen_old_[last]->end();" "${GEN_FULL_SWEEP[@]}"
  "${m[@]}" gen-glue-full-sweep-owed "$a" "$b" "${GEN_GLUE[@]}" "$P_PAYS" \
    "  rust_gen_full_next_ = false;" "" "${GEN_FULL_SWEEP[@]}"
  "${m[@]}" gen-glue-full-sweep-no-room "$a" "$b" "${GEN_GLUE[@]}" "$P_ROOM" \
    $'    rust_gen_ = false;\n    rust_gen_old_count_ = 0;' "    rust_gen_ = false;" "${GEN_FULL_SWEEP[@]}"
  "${m[@]}" gen-glue-full-sweep-spare-first "$a" "$b" "${GEN_GLUE[@]}" \
    "handover: the page list is the old pages in table order, then the kept page of top 0" \
    $'    Chunk* page = chunks[first_free];\n    space_->chunk_list_.append(page);' \
    $'    Chunk* page = chunks[first_free];\n    space_->chunk_list_.prepend(page);' "${GEN_FULL_SWEEP[@]}"
  # The VM's collection (slow tier; the property each kills): the heap's
  # first page left with the pages taken of before (first page young); a
  # skipped full collection that pays the full collection owed (skipped);
  # then, as for the glue alone, a collection that ran leaving it owed,
  # gen_kept() as tn_, the window left open, the pages not moved, the tail
  # left (two pages), and after an evacuation the young page not counted.
  "${m[@]}" gc-rebuild-gen-empty-first "$a" "$b" "${GEN_REBUILD[@]}" "handover: the heap's first page is young" \
    $'    rust_gen_old_bytes_ = 0;\n    copying_pages_since_gc_ = 1;' "    rust_gen_old_bytes_ = 0;" "${GEN_EMPTY[@]}"
  "${m[@]}" gc-rebuild-gen-sweep-skip-pays "$a" "$b" "${GEN_REBUILD[@]}" \
    "handover: a skipped full collection changes no generational state" \
    $'    copying_pages_since_gc_ = pages_since;\n    return;' \
    $'    copying_pages_since_gc_ = pages_since;\n    rust_gen_full_next_ = false;\n    return;' "${GEN_SWEEP[@]}"
  "${m[@]}" gc-rebuild-gen-sweep-owed "$a" "$b" "${GEN_REBUILD[@]}" "$P_PAYS" \
    "  rust_gen_full_next_ = false;" "" "${GEN_SWEEP[@]}"
  "${m[@]}" gc-rebuild-gen-sweep-kept-tn "$a" "$b" "${GEN_REBUILD[@]}" "$P_OLD (after a compaction the first tn pages)" \
    "    if (sweep_) return kept_pages_;" "" "${GEN_SWEEP[@]}"
  "${m[@]}" gc-rebuild-gen-sweep-open "$a" "$b" "${GEN_REBUILD[@]}" "$P_CLOSED" \
    "    semi_space_.limit_ = top;" "    semi_space_.limit_ = rust_gen_old_[last]->end();" "${GEN_SWEEP[@]}"
  # Two pages and the evacuation: ILP32 only (their compacting and
  # sweeping bases need 8-16 GB at ILP32, 12-26 GB at LP64 without
  # generations; with them more: beyond the slow tier's pool at LP64).
  [ "$a" = ILP32 ] || continue
  spawn gen_sweep_job gc-rebuild-gen-sweep-two "$a" "$b" "${GEN_REBUILD[@]}" "${GEN_SWEEP_TWO[@]}"
  spawn gen_sweep_job gc-rebuild-gen-evac "$a" "$b" "${GEN_REBUILD[@]}" "${GEN_EVAC[@]}"
  spawn gen_sweep_job gc-rebuild-gen-evac-target "$a" "$b" "${GEN_REBUILD[@]}" "${GEN_EVAC_TARGET[@]}"
  "${m[@]}" gc-rebuild-gen-sweep-two-unmoved "$a" "$b" "${GEN_REBUILD[@]}" "$P_OLD (after a compaction the first tn pages)" \
    $'      chunks[j] = chunks[i];\n      tused[j] = tused[i];' "      tused[j] = tused[i];" "${GEN_SWEEP_TWO[@]}"
  "${m[@]}" gc-rebuild-gen-sweep-two-tail "$a" "$b" "${GEN_REBUILD[@]}" "$P_TAIL" \
    "  rust_tail_chunk_ = null;  // No allocation into the tail of a kept page." "" "${GEN_SWEEP_TWO[@]}"
  "${m[@]}" gc-rebuild-gen-evac-owed "$a" "$b" "${GEN_REBUILD[@]}" "$P_PAYS" \
    "  rust_gen_full_next_ = false;" "" "${GEN_EVAC[@]}"
  "${m[@]}" gc-rebuild-gen-evac-target-young "$a" "$b" "${GEN_REBUILD[@]}" "$P_YOUNG" \
    $'    rust_gen_clear_cards(chunks[tn], false);\n    copying_pages_since_gc_ = 1;' \
    $'    rust_gen_clear_cards(chunks[tn], false);\n    copying_pages_since_gc_ = 0;' "${GEN_EVAC_TARGET[@]}"
done
