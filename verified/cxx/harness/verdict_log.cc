// Copyright (C) 2026 Toit contributors.
//
// This library is free software; you can redistribute it and/or
// modify it under the terms of the GNU Lesser General Public
// License as published by the Free Software Foundation; version
// 2.1 only.
//
// This library is distributed in the hope that it will be useful,
// but WITHOUT ANY WARRANTY; without even the implied warranty of
// MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the GNU
// Lesser General Public License for more details.
//
// The license can be found in the file `LICENSE` in the top level
// directory of this repository.

// The verdict log of a kept certificate block (format note 18, "The verdict
// log", "The verdict log's bytes"): the device C++ of src/flash_allocation.cc
// that decides whether a program installed under another verification epoch
// starts without being verified again (certificate_block_size,
// verdict_log_start, kept_certificate_block_size, program_certificate_size,
// is_free_record, is_record_of, program_reverified, record_reverification,
// reverification, keep_reverification), on a flash region whose bytes are
// arbitrary and whose writes only clear bits.
//
// The region is one object of exactly the registry's size (FlashRegistry::
// allocations_size, arbitrary): ESBMC's pointer checks make every read and
// write below region_limit (property 5 of the review). The image: a header
// page at the region's start, the certificate block right after it (its
// length arbitrary near a page end: 0 to CXXV_SLOTS slots of log, a block
// of two pages, a block that does not fit), then whatever the region holds
// (another image's bytes: arbitrary, so forged records). The certificate's
// bytes are arbitrary too. Steps:
//   1. The commit (kept_certificate_block_size on the arbitrary bytes): the
//      log is granted exactly when the block fits the image, has a slot
//      and every byte of the log is erased (P2), and the block is 8 + len
//      bytes rounded up to a page (P6).
//   2. The history: the header's log bit is the commit's (precondition C3:
//      no client sets bit 4; C1: no firmware that can run the registry
//      gives the log's pages to another image), and each slot of a granted
//      log is erased or a record of an arbitrary epoch and checksum some of
//      whose bits a write cut short left set (writes only clear bits).
//   3. One of: the scan (program_reverified: true only with a whole record
//      of this epoch and image in the log, P3), the start's decision
//      (reverification: accepted only with the cache's verdict or such a
//      record, P3), or keeping a verdict (keep_reverification after
//      writes during the verification or none: nothing kept after one,
//      C4; a record only inside the log, whole, P2; kept in the log or the
//      cache without one, and in the log when it has a free slot or the
//      record and the write works, live).
// P4: a slot a cut-short write of a record of (e, c) left matches no
// (e', c') but (e, c), and then is that record.
// Trusted, stated as the stubs: the verdict cache (is_verified,
// is_rejected: arbitrary answers; set_verified keeps a verdict only at the
// current generation) and the write counter (every write_chunk clears the
// cache once: one generation).

#include <stdlib.h>
#include "prelude.h"

// The verification epoch of the firmware under test: arbitrary.
unsigned cxxv_epoch;
#define TOIT_VERIFICATION_EPOCH cxxv_epoch

#define private public
#define protected public
#include "flash_allocation.cc"
#undef protected
#undef private

using namespace toit;

#ifndef CXXV_SLOTS
#define CXXV_SLOTS 3
#endif

// --- The registry's flash and the verdict cache (stubs). ---

uint8* FlashRegistry::allocations_memory_ = null;
static int region_size;
static uword generation;
static int write_calls;
// The log as the specification gives it (format note 18), as offsets in the
// region: from the block plus 8 + len rounded up to a slot to the block plus
// 8 + len rounded up to a page. (The harness reads the region through
// offsets from its object, so ESBMC keeps the reads on it.)
static word spec_log_start;
static word spec_end;
static bool cache_accepted;
static bool cache_rejected;
static bool cache_kept;
static bool last_whole;
static bool last_ok;

int FlashRegistry::allocations_size() { return region_size; }

void FlashRegistry::flush() {}

// A write clears the verdict cache once (clear_verified: a generation) and
// clears at most the bits it should: a write cut short leaves an arbitrary
// subset of them set. It may report success or failure either way.
bool FlashRegistry::write_chunk(const void* chunk, word offset, word size) {
  generation++;
  write_calls++;
  CXXV_ASSERT(spec_log_start <= offset && offset + size <= spec_end &&
              (offset - spec_log_start) % FlashAllocation::VERDICT_RECORD_SIZE == 0 &&
              size == FlashAllocation::VERDICT_RECORD_SIZE,
              "P2: a record is written into one slot of the log the commit checked");
  const uint8* data = reinterpret_cast<const uint8*>(chunk);
  bool whole = nondet_bool();
  last_whole = whole;
  for (word i = 0; i < size; i++) {
    uint8 kept = whole ? 0 : nondet_uchar();
    allocations_memory_[offset + i] &= static_cast<uint8>(data[i] | kept);
  }
  last_ok = nondet_bool();
  return last_ok;
}

bool FlashRegistry::is_verified(const FlashAllocation* allocation) { return cache_accepted; }
bool FlashRegistry::is_rejected(const FlashAllocation* allocation) { return cache_rejected; }
uword FlashRegistry::verified_generation() { return generation; }

bool FlashRegistry::set_verified(const FlashAllocation* allocation, uword at) {
  if (at != generation) return false;
  cache_kept = true;
  return true;
}

bool FlashRegistry::set_rejected(const FlashAllocation* allocation, uword at) {
  return at == generation;
}

// --- The harness. ---

static uint32 read_word(word offset) {
  return *reinterpret_cast<const uint32*>(FlashRegistry::allocations_memory_ + offset);
}

// Whether the slot at [slot] holds exactly the record of [epoch] and [checksum].
static bool holds_record(word slot, uint32 epoch, uint32 checksum) {
  return read_word(slot) == epoch && read_word(slot + 4) == ~epoch &&
         read_word(slot + 8) == checksum && read_word(slot + 12) == ~checksum;
}

// Whether a slot of the log holds the record of [epoch] and [checksum].
// (The harness's loops have constant bounds: a log has at most CXXV_SLOTS
// slots.)
static bool log_holds_record(uint32 epoch, uint32 checksum) {
  bool found = false;
  for (int i = 0; i < CXXV_SLOTS; i++) {
    word slot = spec_log_start + i * FlashAllocation::VERDICT_RECORD_SIZE;
    if (slot + FlashAllocation::VERDICT_RECORD_SIZE <= spec_end && holds_record(slot, epoch, checksum)) {
      found = true;
    }
  }
  return found;
}

// Whether a slot of the log is erased.
static bool log_has_free_slot() {
  bool found = false;
  for (int i = 0; i < CXXV_SLOTS; i++) {
    word slot = spec_log_start + i * FlashAllocation::VERDICT_RECORD_SIZE;
    if (slot + FlashAllocation::VERDICT_RECORD_SIZE <= spec_end &&
        read_word(slot) == 0xffffffffu && read_word(slot + 4) == 0xffffffffu &&
        read_word(slot + 8) == 0xffffffffu && read_word(slot + 12) == 0xffffffffu) {
      found = true;
    }
  }
  return found;
}

int main() {
  static_assert(WORD_BIT_SIZE == CXXV_WORD_BITS, "target word width");
  cxxv_epoch = nondet_uint();
  const uint32 epoch = cxxv_epoch;
  const word page = FLASH_PAGE_SIZE;
  const word slot_size = FlashAllocation::VERDICT_RECORD_SIZE;

  // P4: a cut-short write of a record onto an erased slot.
  {
    uint32 e = nondet_uint();
    uint32 c = nondet_uint();
    uint32 record[4] = { e, ~e, c, ~c };
    uint32 slot[4];
    for (int i = 0; i < 4; i++) slot[i] = record[i] | nondet_uint();
    uint32 e2 = nondet_uint();
    uint32 c2 = nondet_uint();
    if (is_record_of(slot, e2, c2)) {
      CXXV_ASSERT(e2 == e && c2 == c &&
                  slot[0] == record[0] && slot[1] == record[1] &&
                  slot[2] == record[2] && slot[3] == record[3],
                  "P4: a cut-short record matches only its own epoch and checksum, whole");
    }
  }

  // The region: the header page, the block's page and up to CXXV_SLOTS
  // slots of the next page; any size that holds the header page.
  region_size = nondet_int();
  CXXV_ASSUME(page < region_size && region_size <= 2 * page + CXXV_SLOTS * slot_size);
  uint8* region = static_cast<uint8*>(malloc(region_size));
  CXXV_ASSUME(region != null);
  // The region lies on one side of the signed midpoint of the address space
  // (FlashRegistry::offset subtracts addresses as words): the hosts' user
  // space and the devices' flash mappings (below 0x80000000) do.
  CXXV_ASSUME(static_cast<word>(reinterpret_cast<uword>(region)) > 0 &&
              static_cast<word>(reinterpret_cast<uword>(region) + region_size) > 0);
  FlashRegistry::allocations_memory_ = region;

  // The header: a program of one page, untrusted, with the verdict bit and
  // a kept certificate (the other flags arbitrary), an arbitrary checksum
  // and an arbitrary epoch in its uuid.
  FlashAllocation* allocation = reinterpret_cast<FlashAllocation*>(region);
  FlashAllocation::Header* header = &allocation->header_;
  header->marker_ = FlashAllocation::Header::FORMAT_MARKER;
  header->type_ = FLASH_ALLOCATION_TYPE_PROGRAM;
  header->size_in_pages_ = 1;
  uint8 flags = nondet_uchar();
  flags &= ~FlashAllocation::Header::FLAGS_PROGRAM_HAS_ASSETS_MASK;
  flags &= ~FlashAllocation::Header::FLAGS_PROGRAM_VERDICT_LOG_MASK;
  const uint32 checksum = header->checksum_;

  // The block right after the page: its length near a page end.
  const word block = page;
  word length = nondet_word();
  CXXV_ASSUME(page - 2 * 4 - CXXV_SLOTS * slot_size - (slot_size - 1) <= length &&
              length <= page - 2 * 4 + slot_size);
  CXXV_ASSUME(block + 8 <= region_size);
  reinterpret_cast<uint32*>(region + block)[0] = FlashAllocation::CERTIFICATE_BLOCK_MARKER;
  reinterpret_cast<uint32*>(region + block)[1] = static_cast<uint32>(length);
  word spec_size = (2 * 4 + length + page - 1) & ~(page - 1);
  spec_log_start = block + ((2 * 4 + length + slot_size - 1) & ~(slot_size - 1));
  spec_end = block + spec_size;

  // 1. The commit: the image ends somewhere in the region.
  word image_end = nondet_word();
  CXXV_ASSUME(block + 8 <= image_end && image_end <= region_size);
  uint8 metadata[5] = { flags, 0, 0, 0, 0 };
  metadata[0] |= nondet_bool() ? FlashAllocation::Header::FLAGS_PROGRAM_VERDICT_LOG_MASK : 0;
  word kept = FlashAllocation::kept_certificate_block_size(
      region + block, length, region + image_end, metadata);
  CXXV_ASSERT(kept == spec_size, "P6: the kept block is 8 + len bytes rounded up to a page");
  bool granted = (metadata[0] & FlashAllocation::Header::FLAGS_PROGRAM_VERDICT_LOG_MASK) != 0;
  bool fits = spec_end <= image_end && spec_log_start + slot_size <= spec_end;
  if (granted) {
    CXXV_ASSERT(fits, "P2: the commit grants a log only inside the image, with a slot");
  }
  if (fits) {
    bool erased = true;
    for (int i = 0; i < CXXV_SLOTS * slot_size; i++) {
      word p = spec_log_start + i;
      if (p < spec_end && region[p] != 0xff) erased = false;
    }
    CXXV_ASSERT(granted == erased, "P2: the commit grants the log exactly when all of it is erased");
  }

  // 2. The header as the commit wrote it, and the history of the log.
  header->metadata_[0] = flags | (granted ? FlashAllocation::Header::FLAGS_PROGRAM_VERDICT_LOG_MASK : 0);
  if (granted) {
    for (int i = 0; i < CXXV_SLOTS; i++) {
      word slot = spec_log_start + i * slot_size;
      if (slot + slot_size <= spec_end && nondet_bool()) {
        uint32 e = nondet_uint();
        uint32 c = nondet_uint();
        uint32* words = reinterpret_cast<uint32*>(region + slot);
        words[0] = e | nondet_uint();
        words[1] = ~e | nondet_uint();
        words[2] = c | nondet_uint();
        words[3] = ~c | nondet_uint();
      }
    }
  }
  if (allocation->program_has_certificate()) {
    word size = allocation->program_certificate_size(null, null);
    CXXV_ASSERT(size == 0 || size == spec_size, "P6: the block is 8 + len bytes rounded up to a page");
  }

  // 3. One of the scan, the start's decision, keeping a verdict.
  cache_accepted = nondet_bool();
  cache_rejected = nondet_bool();
  // CXXV_STEP: one of them per job (0 the scan, 1 the start's decision, 2
  // keeping a verdict); all three without it.
#ifdef CXXV_STEP
  const int step = CXXV_STEP;
#else
  int step = nondet_int();
#endif
  if (step == 0) {
    if (allocation->program_reverified()) {
      CXXV_ASSERT(granted && log_holds_record(epoch, checksum),
                  "P3: the scan finds only a whole record of this epoch and image in the log");
    }
  } else if (step == 1) {
    FlashAllocation::Reverification state = allocation->reverification();
    if (state == FlashAllocation::REVERIFICATION_ACCEPTED) {
      CXXV_ASSERT(cache_accepted || (granted && log_holds_record(epoch, checksum)),
                  "P3: a start without verification has the cache's verdict or a whole record in the log");
    }
  } else {
    uword at = generation;
    bool foreign = nondet_bool();
    if (foreign) generation++;
    bool free_slot = granted && log_has_free_slot();
    bool found = granted && log_holds_record(epoch, checksum);
    const char* reason = null;
    FlashAllocation::ReverificationKept result = allocation->keep_reverification(at, &reason);
    if (foreign) {
      CXXV_ASSERT(result == FlashAllocation::KEPT_NOT && write_calls == 0 && !cache_kept,
                  "C4: a verdict computed while the flash was written is kept nowhere");
    }
    if (result == FlashAllocation::KEPT_IN_LOG) {
      CXXV_ASSERT(granted && log_holds_record(epoch, checksum),
                  "C4: a verdict kept in the log is a whole record of this epoch and image");
    }
    if (result == FlashAllocation::KEPT_FOR_BOOT) {
      CXXV_ASSERT(!foreign && cache_kept, "C4: a verdict kept for the boot is in the cache");
    }
    if (!foreign) {
      CXXV_ASSERT(result != FlashAllocation::KEPT_NOT, "live: a verdict is kept when nothing was written meanwhile");
    }
    if (!foreign && (found || free_slot) && allocation->program_has_verdict_bit() &&
        allocation->program_has_verdict_log() && (write_calls == 0 || (last_whole && last_ok))) {
      CXXV_ASSERT(result == FlashAllocation::KEPT_IN_LOG,
                  "live: a log with a free slot or the record keeps the verdict when its write works");
    }
  }
  return 0;
}
