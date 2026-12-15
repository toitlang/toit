# Copyright (C) 2026 Toit contributors.
#
# The model-checker jobs of the proved minor collection's glue (CMake
# TOIT_SANDBOX_RUST_GC_GEN, hosts only; verified/gc/GENERATIONAL.md sections
# 15.6 and 16.2; T1 and T2 are PROPOSED, awaiting the owner), families and
# mutants in this one file (sourced by run.sh with the other areas: every
# helper is defined), so that they merge apart from the other areas. The
# harness is ../harness/gen_glue.cc; the functions under test are extracted
# from src/sandbox_gc.cc (gen_glue_inc), as heap_quota_inc does for the
# whole-heap glue. Hosts only: LP64 and ILP32 (the option is not offered for
# devices).

GEN_GLUE_CONFIG=(-DTOIT_SANDBOX_COPYING_HEAP -DTOIT_SANDBOX_RUST_GC -DTOIT_SANDBOX_RUST_GC_GEN)

# gen_glue_inc SRC DIR: the functions under test, each found once, into
# DIR/gen_glue.inc.
gen_glue_inc() {
  local src="$1" inc="$2"
  mkdir -p "$inc" &&
  awk '/^static uword rust_gen_young_table\(|^static void rust_gen_sort_words\(|^static void rust_gen_old_tables\(|^static void rust_gen_find_running\(|^static Chunk\* rust_gen_relink\(|^struct OldPages \{$|^static bool rust_gen_is_old\(|^bool TwoSpaceHeap::rust_gen_clear_cards\(|^void TwoSpaceHeap::rust_gen_fresh_page\(|^bool TwoSpaceHeap::rust_gen_reserve\(|^bool TwoSpaceHeap::rust_gen_old_reserve\(|^bool TwoSpaceHeap::rust_gen_active\(|^bool TwoSpaceHeap::rust_gen_minor_allowed\(|^void TwoSpaceHeap::rust_gen_after_full\(/ { active=1; found++ }
       active { print }
       active && /^}/ { active=0 }
       END { if (found != 14 || active) exit 1 }' "$src/sandbox_gc.cc" > "$inc/gen_glue.inc" &&
  # The same without rust_gen_clear_cards (job 11 stubs it by the contract
  # job 5 checks).
  awk '/^bool TwoSpaceHeap::rust_gen_clear_cards\(/ { skip=1 } !skip { print } skip && /^}/ { skip=0 }' \
    "$inc/gen_glue.inc" > "$inc/gen_glue_nocards.inc"
}
# gen_glue JOB ABI BITS JOBNUMBER [OPTIONS...]: the family JOB (properties
# hold) for CXXV_GEN_JOB=JOBNUMBER.
gen_glue() {
  local job="$1" abi="$2" bits="$3" number="$4" name="$1/$2"
  shift 4
  filtered_out "${name%%/*}" "${name#*/}" && return 0
  local inc="$ACXX_WORK/$job-$(abi_tag "$abi" "$bits")"
  rm -rf "$inc"
  gen_glue_inc "${CXXV_SRC:-$REPO_ROOT/src}" "$inc" || { echo "FAIL  $name: the functions under test are not found once each"; return 1; }
  cpp_equivalence "$job" "$abi" "$bits" gen_glue "-I$inc" "${GEN_GLUE_CONFIG[@]}" -DCXXV_GEN_JOB="$number" "$@"
}
# gen_glue_mutant JOB ABI BITS JOBNUMBER PROPERTY FROM TO [OPTIONS...]: a
# defect of src/sandbox_gc.cc that must violate PROPERTY in family
# JOBNUMBER's job.
gen_glue_mutant() {
  local job="$1" abi="$2" bits="$3" number="$4" property="$5" from="$6" to="$7"
  shift 7
  mc_select "$job/$abi" || return 0
  local inc="$ACXX_WORK/$job-$(abi_tag "$abi" "$bits")"
  rm -rf "$inc"
  MUTANT_PREPARE="gen_glue_inc {SRC} $inc" cpp_violation "$job" "$abi" "$bits" gen_glue sandbox_gc.cc \
    "$property" "$from" "$to" "-I$inc" "${GEN_GLUE_CONFIG[@]}" -DCXXV_GEN_JOB="$number" "$@"
}

for abi in LP64:64 ILP32:32; do
  a="${abi%:*}" b="${abi#*:}"
  # 1 RELINK (T2): the page list after a minor collection.
  spawn gen_glue gen-glue-relink "$a" "$b" 1 --unwind 8
  # The kept young page's new top not recorded (its used words stale).
  spawn gen_glue_mutant gen-glue-relink-top "$a" "$b" 1 \
    "relink: a kept young page is old with its new top" \
    "      used[no + i] = tused[i];" "" --unwind 8
  # The second freed young page kept as the fresh page (the first leaks).
  spawn gen_glue_mutant gen-glue-relink-spare "$a" "$b" 1 \
    "freed: the first freed young page is the fresh page" \
    "    } else if (i == tn) {" "    } else if (i == tn + 1) {" --unwind 8
  # 2 YOUNG TABLE (T1 E1, E8).
  spawn gen_glue gen-glue-young-table "$a" "$b" 2 --unwind 5
  # Every young page put at the table's start (the others never filled).
  spawn gen_glue_mutant gen-glue-young-table-slot "$a" "$b" 2 \
    "young_table: the table holds the young pages only" \
    "    uword j = count++;" "    uword j = 0; count++;" --unwind 5
  # 8 OLD TABLES (T1 E6).
  spawn gen_glue gen-glue-old-tables "$a" "$b" 8 --unwind 4
  # The sorted copy filled with the first page's start only.
  spawn gen_glue_mutant gen-glue-old-tables-sort "$a" "$b" 8 \
    "old_tables: the sorted starts are sorted" \
    "    osorted[p] = otab[p];" "    osorted[p] = otab[0];" --unwind 4
  # 4 RUNNING (T1 E7).
  spawn gen_glue gen-glue-running "$a" "$b" 4 --unwind 8
  # A stack at the page's used words (beyond its objects) counted as on it.
  spawn gen_glue_mutant gen-glue-running-bound "$a" "$b" 4 \
    "running: the stack starts below the page's used words" \
    "    if (otab[p] <= address && address < otab[p] + (oused[p] << WORD_SHIFT)) {" \
    "    if (otab[p] <= address && address <= otab[p] + (oused[p] << WORD_SHIFT)) {" --unwind 8
  # 5 CARDS (T2: only the heap's own card bytes); a page has 128 (LP64) or
  # 256 (ILP32) card bytes, the harness three pages' worth.
  cards_unwind=$((b == 64 ? 390 : 770))
  spawn gen_glue gen-glue-cards "$a" "$b" 5 --unwind "$cards_unwind"
  # One card byte past the page cleared (the next page's, maybe another heap's).
  spawn gen_glue_mutant gen-glue-cards-overrun "$a" "$b" 5 \
    "cards: no other page's card byte is written" \
    "  memset(from, GcMetadata::NO_NEW_SPACE_POINTERS, to - from);" \
    "  memset(from, GcMetadata::NO_NEW_SPACE_POINTERS, to - from + 1);" --unwind "$cards_unwind"
  # 6 RESERVE (T2: the fallback writes nothing): the tables.
  spawn gen_glue gen-glue-reserve "$a" "$b" 6 --unwind 4
  # The tables freed before the new ones are known to exist.
  spawn gen_glue_mutant gen-glue-reserve-free-first "$a" "$b" 6 \
    "fallback: a failed growth leaves the tables as they were" \
    "  uword* tables = static_cast<uword*>(malloc(words * WORD_SIZE));" \
    "  free(rust_gen_tables_);
  uword* tables = static_cast<uword*>(malloc(words * WORD_SIZE));" --unwind 4
  # 9 OLD RESERVE: the old-page arrays.
  spawn gen_glue gen-glue-old-reserve "$a" "$b" 9 --unwind 4
  # A growth that copies the first old page's record into every slot.
  spawn gen_glue_mutant gen-glue-old-reserve-records "$a" "$b" 9 \
    "records: a successful growth keeps the old pages' records" \
    "    old[i] = rust_gen_old_[i];" \
    "    old[i] = rust_gen_old_[0];" --unwind 4
  # 7 FRESH (T2: the young space starts page-aligned).
  spawn gen_glue gen-glue-fresh "$a" "$b" 7 --unwind 8
  # Without a fresh page the window left open over the last old page's tail.
  spawn gen_glue_mutant gen-glue-fresh-tail "$a" "$b" 7 \
    "fresh: the window is closed at the last old page's top" \
    "    semi_space_.limit_ = top;" "    semi_space_.limit_ = rust_gen_old_[last]->end();" --unwind 8
  # 10 SKIPPED (T2, the fallback: a skipped full collection changes no
  # generational state; the trusted-text review's finding 1).
  spawn gen_glue gen-glue-skipped "$a" "$b" 10 --unwind 4
  # The review's finding put back: the full collection owed forgotten before
  # it is known whether the collection ran.
  spawn gen_glue_mutant gen-glue-skipped-order "$a" "$b" 10 \
    "skipped: a full collection owed stays owed" \
    "  if (!ran) {" "  rust_gen_full_next_ = false;
  if (!ran) {" --unwind 4
  # A minor collection allowed whatever is owed (generations on suffices).
  spawn gen_glue_mutant gen-glue-skipped-allowed "$a" "$b" 10 \
    "skipped: no minor collection before a full collection that ran" \
    "  return !rust_gen_full_next_ && rust_gen_active();" "  return rust_gen_active();" --unwind 4
  # A full collection that ran leaves the one owed owed (no minor ever again).
  spawn gen_glue_mutant gen-glue-skipped-ran "$a" "$b" 10 \
    "ran: a full collection that ran pays the one owed" \
    "  rust_gen_full_next_ = false;" "" --unwind 4
  # The pages taken since the last collection reset by the skipped one.
  spawn gen_glue_mutant gen-glue-skipped-since "$a" "$b" 10 \
    "skipped: the pages taken since the last collection stay" \
    "    copying_pages_since_gc_ = pages_since;" "" --unwind 4
  # 11 FULL (T2, after a full collection that ran; T1 E6's records):
  # rust_gen_after_full's recording branch, the card clearing by job 5's
  # contract (gen_glue_nocards.inc and the harness's stub).
  spawn gen_glue gen-glue-full "$a" "$b" 11 --unwind 5
  # A kept page's new top not recorded.
  spawn gen_glue_mutant gen-glue-full-records "$a" "$b" 11 \
    "full: the kept pages are the old pages in table order with their new tops" \
    "    rust_gen_used_[i] = tused[i];" "" --unwind 5
  # A kept page's cards left as they were (a mark of a dead object would
  # stay; harmless, but not the protocol).
  spawn gen_glue_mutant gen-glue-full-cards "$a" "$b" 11 \
    "full: every kept page's card bytes are cleared" \
    "    rust_gen_clear_cards(chunks[i], false);" "" --unwind 5
  # The collector's reopenable tail kept with generations on.
  spawn gen_glue_mutant gen-glue-full-tail "$a" "$b" 11 \
    "full: with generations on, no kept page's tail is reopened" \
    "  rust_tail_chunk_ = null;  // No allocation into the tail of a kept page." "" --unwind 5
  # The fresh-page rule applied with generations off too (without a spare page).
  spawn gen_glue_mutant gen-glue-full-off "$a" "$b" 11 \
    "full: with generations off, the window and the tail stay as the collector left them" \
    "  if (!rust_gen_active()) {" "  if (!rust_gen_active() && kept_spare) {" --unwind 5
  # No room for the records: generations off, but the stale records kept.
  spawn gen_glue_mutant gen-glue-full-room "$a" "$b" 11 \
    "full: without room for the records, generations are off" \
    "    rust_gen_ = false;
    rust_gen_old_count_ = 0;" "    rust_gen_ = false;" --unwind 5
  # 12 IS OLD (T1 E4 as amended; the is_old of gen-glue-nodes and
  # gen-glue-apply).
  spawn gen_glue gen-glue-is-old "$a" "$b" 12 --unwind 5
  # A key in the byte right after an old page counted as old.
  spawn gen_glue_mutant gen-glue-is-old-bound "$a" "$b" 12 \
    "is_old: a key is old exactly when it lies on an old page" \
    "    } else if (address >= pages->starts[mid] + TOIT_PAGE_SIZE) {" \
    "    } else if (address > pages->starts[mid] + TOIT_PAGE_SIZE) {" --unwind 5
  # 3 NODES (T1 E4 as amended, T2): ../harness/gen_nodes.cc, src/heap.cc.
  # The count and the array (CXXV_GEN_JOB=3). Acting on the verdicts: the
  # family gen-glue-apply below (../harness/gc_nodes.cc).
  spawn cpp_equivalence gen-glue-nodes "$a" "$b" gen_nodes "${GEN_GLUE_CONFIG[@]}" -DCXXV_GEN_JOB=3 --unwind 6
  # A callback node with an old key handed over with its own kind (the
  # collector would DELETE it: stage C's finding put back).
  spawn cpp_violation gen-glue-nodes-old-kind "$a" "$b" gen_nodes heap.cc \
    "nodes: a callback node in list order, the queued kind for an old key" \
    "    uword kind = is_old(data, callable->key()) ? RUST_GC_KIND_TOIT_QUEUED : (callable->keep_after_callback() ? 1 : 0);" \
    "    uword kind = callable->keep_after_callback() ? 1 : 0;" \
    "${GEN_GLUE_CONFIG[@]}" -DCXXV_GEN_JOB=3 --unwind 6
  # 10 ACTING ON THE VERDICTS (T2): ../harness/gc_nodes.cc with
  # CXXV_NODES_MINOR=1, CXXV_NODES_PART=1 (rust_gen_apply_verdicts_of):
  # lists of a registered callback node, a queued node and up to two VM
  # nodes, each key old or young (a
  # VM node with an old key left out of the array, one with a young key
  # after it). The callback nodes' path is the whole-heap one
  # (rust_gc_apply_callback_verdicts, gc-nodes.sh's families and their
  # mutants of the groups verdict, free, delete, lists, keep, queue, order).
  # The ESBMC report of 16.2 was the model checker's (two lambdas of one
  # function given one template instantiation), gone with the per-list
  # functions.
  gen_apply=("${GEN_GLUE_CONFIG[@]}" -DCXXV_NODES_MINOR=1 -DCXXV_NODES_PART=1 -DCXXV_NC=1 -DCXXV_NQ=1 -DCXXV_NV=2 --unwind 6)
  spawn cpp_equivalence gen-glue-apply "$a" "$b" gc_nodes "${gen_apply[@]}"
  # A VM node left out of the array unlinked (leaked) instead of kept.
  spawn cpp_violation gen-glue-apply-left "$a" "$b" gc_nodes heap.cc \
    "left: a VM node left out of the array stays registered with its key, neither freed nor deleted" \
    "    if (is_old(data, vm->key())) return false;" \
    "    if (is_old(data, vm->key())) return true;" \
    "${gen_apply[@]}"
done

