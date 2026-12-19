# Copyright (C) 2026 Toit contributors.
#
# The model-checker jobs of the minor collection's split-promotion glue
# (CMake TOIT_SANDBOX_RUST_GC_GEN; TOIT_SANDBOX_GC_SPLIT, off by default;
# verified/gc/DENSE.md: the amended T1 and T2 are PROPOSED, awaiting an
# independent review), their families and mutants in this one file (sourced
# by run.sh with the other areas: every helper of run.sh is defined; it sorts
# after gen-age.sh and gen.sh, and defines its own). The harness is
# ../harness/gen_split.cc (CXXV_SPLIT_JOB 1: the relinking, the window and
# the card bytes; 2: the keep bytes from the slot buffer); the functions under
# test are extracted from src/sandbox_gc.cc (gen_split_inc). Hosts only:
# LP64 and ILP32.

GEN_SPLIT_CONFIG=(-DTOIT_SANDBOX_COPYING_HEAP -DTOIT_SANDBOX_RUST_GC -DTOIT_SANDBOX_RUST_GC_GEN)

# gen_split_inc SRC DIR: the functions under test, each found once, in the
# source's order, into DIR/gen_split.inc (jobs 1 and 2; the card writers
# rust_gen_clear_cards and rust_gen_set_cards are the harness's stubs by
# their contracts there) and DIR/gen_split_cards.inc (job 3: the real
# rust_gen_set_cards; rust_gen_clear_cards' contract is gen-glue-cards').
gen_split_inc() {
  local src="$1" inc="$2"
  mkdir -p "$inc" &&
  awk '/^void TwoSpaceHeap::rust_gen_age_page\(|^bool TwoSpaceHeap::rust_gen_split_wanted\(|^static uword rust_gen_split_index\(|^static void rust_gen_split_keep\(|^uword TwoSpaceHeap::rust_gen_split\(/ { active=1; found++ }
       active { print }
       active && /^}/ { active=0 }
       END { if (found != 5 || active) exit 1 }' "$src/sandbox_gc.cc" > "$inc/gen_split.inc" &&
  awk '/^void TwoSpaceHeap::rust_gen_set_cards\(/ { active=1; found++ }
       active { print }
       active && /^}/ { active=0 }
       END { if (found != 1 || active) exit 1 }' "$src/sandbox_gc.cc" > "$inc/gen_split_cards.inc"
}
# gen_split JOB ABI BITS NUMBER [OPTIONS...]: the family JOB (properties
# hold) for CXXV_SPLIT_JOB=NUMBER.
gen_split() {
  local job="$1" abi="$2" bits="$3" number="$4" name="$1/$2"
  shift 4
  filtered_out "${name%%/*}" "${name#*/}" && return 0
  local inc="$ACXX_WORK/$job-$(abi_tag "$abi" "$bits")"
  rm -rf "$inc"
  gen_split_inc "${CXXV_SRC:-$REPO_ROOT/src}" "$inc" || { echo "FAIL  $name: the functions under test are not found once each"; return 1; }
  cpp_equivalence "$job" "$abi" "$bits" gen_split "-I$inc" "${GEN_SPLIT_CONFIG[@]}" -DCXXV_SPLIT_JOB="$number" "$@"
}
# gen_split_mutant JOB ABI BITS NUMBER PROPERTY FROM TO [OPTIONS...]: a
# defect of src/sandbox_gc.cc that must violate PROPERTY.
gen_split_mutant() {
  local job="$1" abi="$2" bits="$3" number="$4" property="$5" from="$6" to="$7"
  shift 7
  mc_select "$job/$abi" || return 0
  local inc="$ACXX_WORK/$job-$(abi_tag "$abi" "$bits")"
  rm -rf "$inc"
  MUTANT_PREPARE="gen_split_inc {SRC} $inc" cpp_violation "$job" "$abi" "$bits" gen_split sandbox_gc.cc \
    "$property" "$from" "$to" "-I$inc" "${GEN_SPLIT_CONFIG[@]}" -DCXXV_SPLIT_JOB="$number" "$@"
}

for abi in LP64:64 ILP32:32; do
  a="${abi%:*}" b="${abi#*:}"
  # The loops: the page list (6 pages), the old pages (2), the kept and
  # freed pages (3), the binary search (2); the card writers are stubs by
  # their contracts here (job 3 and gen-glue-cards check them).
  split_unwind=8
  spawn gen_split gen-glue-split "$a" "$b" 1 --unwind "$split_unwind"
  # The page kept young freed with the others.
  spawn gen_split_mutant gen-glue-split-free-young "$a" "$b" 1 \
    "split_relink: no kept page is freed" \
    "  for (uword i = tn; i < nf; i++) ObjectMemory::free_chunk(young[i]);" \
    "  for (uword i = m; i < nf; i++) ObjectMemory::free_chunk(young[i]);" --unwind "$split_unwind"
  # The last kept page recorded as an old page too (promoted and young).
  spawn gen_split_mutant gen-glue-split-records "$a" "$b" 1 \
    "split_old: the old records grow by the promoted pages with their new tops" \
    "  rust_gen_old_count_ = no + m;" "  rust_gen_old_count_ = no + tn;" --unwind "$split_unwind"
  # The window opened at the young page's start (over its survivors).
  spawn gen_split_mutant gen-glue-split-window "$a" "$b" 1 \
    "split_window: the window is the young page's tail from its new top" \
    "  rust_gen_age_page(young[m], tused[m]);" "  rust_gen_age_page(young[m], 0);" --unwind "$split_unwind"
  # The promoted pages' card bytes left as they were (not set).
  spawn gen_split_mutant gen-glue-split-promo-cards "$a" "$b" 1 \
    "promo_cards: every card byte of a promoted page is set" \
    "    rust_gen_set_cards(young[i]);" "" --unwind "$split_unwind"
  # The keep bytes ignored: every old page's cards cleared as without the split.
  spawn gen_split_mutant gen-glue-split-cards-ok "$a" "$b" 1 \
    "split_cards_ok: a kept old page's card bytes are not written" \
    "    if (index < no && keep[index] != 0) continue;" "    if (index < no && keep[index] == 0xff) continue;" --unwind "$split_unwind"
  # The split at a last page filled to exactly the percentage.
  spawn gen_split_mutant gen-glue-split-when "$a" "$b" 1 \
    "split_when: the split applies exactly when the last kept page is filled below the percentage" \
    "  return pct > 0 && tn >= 1 && (used << WORD_SHIFT) * 100 < static_cast<uword>(pct) * TOIT_PAGE_SIZE;" \
    "  return pct > 0 && tn >= 1 && (used << WORD_SHIFT) * 100 <= static_cast<uword>(pct) * TOIT_PAGE_SIZE;" --unwind "$split_unwind"
  # The keep bytes from the slot buffer (job 2).
  spawn gen_split gen-glue-split-keep "$a" "$b" 2 --unwind 4
  # The first gathered slot skipped.
  spawn gen_split_mutant gen-glue-split-keep-first "$a" "$b" 2 \
    "keep_ok: the page of a gathered slot that refers to the young page keeps its cards" \
    "  for (uword i = 0; i < room && sbuf[i] != 0; i++) {" "  for (uword i = 1; i < room && sbuf[i] != 0; i++) {" --unwind 4
  # The young page's top taken as its end (a slot above the top counts).
  spawn gen_split_mutant gen-glue-split-keep-range "$a" "$b" 2 \
    "keep_exact: only a page with such a slot keeps its cards" \
    "    if ((w & 3) != 1 || w - 1 < low || w - 1 >= high) continue;" "    if ((w & 3) != 1 || w - 1 < low || w - 1 > high) continue;" --unwind 4
  # rust_gen_set_cards (job 3): it writes exactly the page's card bytes, all
  # non-zero (a page's card bytes: 128 at LP64, 256 at ILP32: 32 KB pages).
  spawn gen_split gen-glue-split-set-cards "$a" "$b" 3 --unwind 260
  # One card byte past the page set (the next page's, maybe another heap's).
  spawn gen_split_mutant gen-glue-split-set-cards-overrun "$a" "$b" 3 \
    "set_cards: no other page's card byte is written" \
    "  memset(from, GcMetadata::NEW_SPACE_POINTERS, to - from);" "  memset(from, GcMetadata::NEW_SPACE_POINTERS, to - from + 1);" --unwind 260
done
