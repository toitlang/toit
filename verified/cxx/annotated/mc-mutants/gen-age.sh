# Copyright (C) 2026 Toit contributors.
#
# The model-checker job of the minor collection's aging glue (CMake
# TOIT_SANDBOX_RUST_GC_GEN, hosts only; TOIT_SANDBOX_GC_AGE_PCT, off by
# default; verified/gc/SMALLHEAPS.md sections 5.2 and 5.8: the amended T1
# and T2 are PROPOSED, awaiting the owner), its family and mutants in this
# one file (sourced by run.sh with the other areas: every helper of run.sh is
# defined; it sorts before gen.sh, so it defines its own). The harness is
# ../harness/gen_age.cc; the functions under test are extracted from
# src/sandbox_gc.cc (gen_age_inc). Hosts only: LP64 and ILP32 (the option is
# not offered for devices).

GEN_AGE_CONFIG=(-DTOIT_SANDBOX_COPYING_HEAP -DTOIT_SANDBOX_RUST_GC -DTOIT_SANDBOX_RUST_GC_GEN)

# gen_age_inc SRC DIR: the functions under test, each found once, into
# DIR/gen_age.inc.
gen_age_inc() {
  local src="$1" inc="$2"
  mkdir -p "$inc" &&
  awk '/^bool TwoSpaceHeap::rust_gen_age_wanted\(|^void TwoSpaceHeap::rust_gen_age_page\(|^bool TwoSpaceHeap::rust_gen_age\(/ { active=1; found++ }
       active { print }
       active && /^}/ { active=0 }
       END { if (found != 3 || active) exit 1 }' "$src/sandbox_gc.cc" > "$inc/gen_age.inc"
}
# gen_age JOB ABI BITS [OPTIONS...]: the family JOB (properties hold).
gen_age() {
  local job="$1" abi="$2" bits="$3" name="$1/$2"
  shift 3
  filtered_out "${name%%/*}" "${name#*/}" && return 0
  local inc="$ACXX_WORK/$job-$(abi_tag "$abi" "$bits")"
  rm -rf "$inc"
  gen_age_inc "${CXXV_SRC:-$REPO_ROOT/src}" "$inc" || { echo "FAIL  $name: the functions under test are not found once each"; return 1; }
  cpp_equivalence "$job" "$abi" "$bits" gen_age "-I$inc" "${GEN_AGE_CONFIG[@]}" "$@"
}
# gen_age_mutant JOB ABI BITS PROPERTY FROM TO [OPTIONS...]: a defect of
# src/sandbox_gc.cc that must violate PROPERTY.
gen_age_mutant() {
  local job="$1" abi="$2" bits="$3" property="$4" from="$5" to="$6"
  shift 6
  mc_select "$job/$abi" || return 0
  local inc="$ACXX_WORK/$job-$(abi_tag "$abi" "$bits")"
  rm -rf "$inc"
  MUTANT_PREPARE="gen_age_inc {SRC} $inc" cpp_violation "$job" "$abi" "$bits" gen_age sandbox_gc.cc \
    "$property" "$from" "$to" "-I$inc" "${GEN_AGE_CONFIG[@]}" "$@"
}

for abi in LP64:64 ILP32:32; do
  a="${abi%:*}" b="${abi#*:}"
  # The loops: the page list (at most 5 pages), the old pages (2), the freed
  # pages (2), the kept pages (3). (A mutant that cleared a page's cards
  # with rust_gen_clear_cards would need its memset unrolled over 128 or
  # 256 bytes; the card mutants write one card byte per page instead.)
  age_unwind=8
  spawn gen_age gen-glue-age "$a" "$b" --unwind "$age_unwind"
  # The old pages' cards cleared as without aging (each page's first card
  # byte here): a survivor's old referrer may lose its mark.
  spawn gen_age_mutant gen-glue-age-old-cards "$a" "$b" \
    "age_cards_ok: a non-zero card byte of a qualifying slot's page stays non-zero" \
    "  for (uword p = 0; p < rust_gen_old_count_; p++) list->append(rust_gen_old_[p]);" \
    "  for (uword p = 0; p < rust_gen_old_count_; p++) list->append(rust_gen_old_[p]);
  for (uword p = 0; p < rust_gen_old_count_; p++) *GcMetadata::remembered_set_for(rust_gen_old_[p]->start()) = GcMetadata::NO_NEW_SPACE_POINTERS;" --unwind "$age_unwind"
  # The freed young pages' cards cleared (as the non-aging path clears the
  # fresh page's; the first card byte here): a card byte written.
  spawn gen_age_mutant gen-glue-age-freed-cards "$a" "$b" \
    "aging_cards: no card byte is written" \
    "  for (uword i = 1; i < nf; i++) ObjectMemory::free_chunk(young[i]);" \
    "  for (uword i = 1; i < nf; i++) { *GcMetadata::remembered_set_for(young[i]->start()) = GcMetadata::NO_NEW_SPACE_POINTERS; ObjectMemory::free_chunk(young[i]); }" --unwind "$age_unwind"
  # The kept page recorded as an old page while it stays young.
  spawn gen_age_mutant gen-glue-age-records "$a" "$b" \
    "aging_old: the old records are unchanged" \
    "  rust_gen_age_page(young[0], tused[0]);
  return true;" \
    "  rust_gen_age_page(young[0], tused[0]);
  rust_gen_old_count_++;
  return true;" --unwind "$age_unwind"
  # Aging after a collection that kept two pages (the second one, which
  # holds survivors, would be freed).
  spawn gen_age_mutant gen-glue-age-two-pages "$a" "$b" \
    "aging_when: the page stays young exactly when one page was kept, filled to at most the percentage" \
    "  return pct > 0 && tn == 1 && " "  return pct > 0 && tn >= 1 && " --unwind "$age_unwind"
  # Every young page freed, the kept one too.
  spawn gen_age_mutant gen-glue-age-free-kept "$a" "$b" \
    "aging_relink: the kept page is not freed" \
    "  for (uword i = 1; i < nf; i++) ObjectMemory::free_chunk(young[i]);" \
    "  for (uword i = 0; i < nf; i++) ObjectMemory::free_chunk(young[i]);" --unwind "$age_unwind"
  # The window opened at the kept page's start (over its survivors).
  spawn gen_age_mutant gen-glue-age-window "$a" "$b" \
    "aging_window: the window is the kept page's tail from its new top" \
    "  semi_space_.top_ = chunk->start() + (used << WORD_SHIFT);" "  semi_space_.top_ = chunk->start();" --unwind "$age_unwind"
done
