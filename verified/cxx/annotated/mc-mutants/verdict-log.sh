# Copyright (C) 2026 Toit contributors.
#
# The mutants of the verdict log's model-checker families (sourced by
# run.sh at the end of its first phase; every helper of run.sh is defined):
# verdict-log-scan, verdict-log-start and verdict-log-keep
# (../harness/verdict_log.cc), each a minimal defect of
# src/flash_allocation.cc that must violate exactly the named property;
# the options are the family job's own. The review of fix/epoch-raw-bytes
# (C2, point 7) named five: the erased check dropped, the log's end off by
# a slot, a complement dropped, the slot loop's bound, a scan past the
# block's page.

# --- verdict-log-scan (-DCXXV_STEP=0) ---
# The commit grants the log without checking that it is erased: a log a
# client filled with records would be believed.
spawn cpp_violation verdict-log-erased-check LP64 64 verdict_log flash_allocation.cc \
  "P2: the commit grants the log exactly when all of it is erased" \
  "    if (*p != 0xff) return size;
" "" -DCXXV_STEP=0 --unwind 49
# The scan takes any slot that is not free for a record: a cut-short
# record, or one of another epoch.
spawn cpp_violation verdict-log-any-record LP64 64 verdict_log flash_allocation.cc \
  "P3: the scan finds only a whole record of this epoch and image in the log" \
  "    if (is_record_of(words, epoch, header_.checksum_)) return true;" "    return true;" \
  -DCXXV_STEP=0 --unwind 49
# The scan's loop reads one slot past the block (`<=` on the slot's start
# instead of its end): past the region when the block ends it (ESBMC's
# bounds check: every read stays below region_limit), else the next image's
# bytes (P3, a harness assertion the recheck drops).
spawn cpp_violation verdict-log-slot-past-end LP64 64 verdict_log flash_allocation.cc \
  "dereference failure: array bounds violated: heap object" \
  "slot + VERDICT_RECORD_SIZE <= end; slot += VERDICT_RECORD_SIZE) {
    const uint32* words = reinterpret_cast<const uint32*>(slot);
    // Records are written in order" \
  "slot <= end; slot += VERDICT_RECORD_SIZE) {
    const uint32* words = reinterpret_cast<const uint32*>(slot);
    // Records are written in order" -DCXXV_STEP=0 --unwind 49
# The block one slot longer (the scheme of 8236291f9: a log that may lie in
# a page older firmware does not count, review C1): a scan past the old page.
spawn cpp_violation verdict-log-past-page ILP32 32 verdict_log flash_allocation.cc \
  "P6: the kept block is 8 + len bytes rounded up to a page" \
  "  return Utils::round_up(2 * static_cast<word>(sizeof(uint32)) + length, FLASH_PAGE_SIZE);" \
  "  return Utils::round_up(2 * static_cast<word>(sizeof(uint32)) + length + VERDICT_RECORD_SIZE, FLASH_PAGE_SIZE);" \
  -DCXXV_STEP=0 --unwind 49
# The epoch complement not compared: a cut-short record of another epoch
# matches this one.
spawn cpp_violation verdict-log-epoch-complement ILP32 32 verdict_log flash_allocation.cc \
  "P4: a cut-short record matches only its own epoch and checksum, whole" \
  "words[1] == ~epoch && " "" -DCXXV_STEP=0 --unwind 49

# --- verdict-log-start (-DCXXV_STEP=1) ---
# The commit checks the log one slot short of the block's end: its last
# slot may hold anything.
for abi in LP64 ILP32; do
  bits=$([ "$abi" = LP64 ] && echo 64 || echo 32)
  spawn cpp_violation verdict-log-end-off-by-a-slot "$abi" "$bits" verdict_log flash_allocation.cc \
    "P2: the commit grants the log exactly when all of it is erased" \
    "  const uint8* log_end = block + size;" "  const uint8* log_end = block + size - VERDICT_RECORD_SIZE;" \
    -DCXXV_STEP=1 --unwind 49
done

# --- verdict-log-keep (-DCXXV_STEP=2 -DCXXV_SLOTS=2) ---
# A verdict computed while the flash was written is recorded anyway.
spawn cpp_violation verdict-log-keep-generation LP64 64 verdict_log flash_allocation.cc \
  "C4: a verdict computed while the flash was written is kept nowhere" \
  "  if (FlashRegistry::verified_generation() != generation) {" "  if (false) {" \
  -DCXXV_STEP=2 -DCXXV_SLOTS=2 --unwind 33
# The record loop stops a slot early (`<` for `<=`): a log whose last slot
# is free is taken for full.
spawn cpp_violation verdict-log-last-slot ILP32 32 verdict_log flash_allocation.cc \
  "live: a log with a free slot or the record keeps the verdict when its write works" \
  "slot + VERDICT_RECORD_SIZE <= end; slot += VERDICT_RECORD_SIZE) {
    const uint32* words = reinterpret_cast<const uint32*>(slot);
    if (is_record_of(words, epoch, checksum)) return true;" \
  "slot + VERDICT_RECORD_SIZE < end; slot += VERDICT_RECORD_SIZE) {
    const uint32* words = reinterpret_cast<const uint32*>(slot);
    if (is_record_of(words, epoch, checksum)) return true;" \
  -DCXXV_STEP=2 -DCXXV_SLOTS=2 --unwind 33
