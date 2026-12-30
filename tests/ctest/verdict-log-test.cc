// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

// The verdict log at the end of a kept certificate block
// (src/flash_allocation.h, FLAGS_PROGRAM_VERDICT_LOG_MASK): where a firmware
// records that it verified an installed untrusted program again after an
// update changed the verification epoch.
//
//   * At commit the VM gives a program a log only if the whole log is erased
//     (a record the image brought along is never taken), fits, and has a
//     slot inside the block's pages (8 + length rounded up to a page: the
//     log never adds a page).
//   * A record holds for this VM's epoch and this allocation's header
//     checksum only; one write per epoch.
//   * A record whose write was cut short (flash writes only clear bits: any
//     subset of the record's zero bits left set) is no record of any epoch,
//     and its slot is skipped.
//   * A full log records nothing more.

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "../../src/top.h"
#include "../../src/flash_allocation.h"
#include "../../src/flash_registry.h"
#include "../../src/os.h"

namespace toit {

static int failures = 0;

#define EXPECT(condition) do { \
  if (!(condition)) { printf("FAIL (line %d): %s\n", __LINE__, #condition); failures++; } \
} while (false)

static const uint8 ID[UUID_SIZE] = {
  0x10, 0x11, 0x12, 0x13, 0x14, 0x15, 0x16, 0x17, 0x18, 0x19, 0x1a, 0x1b, 0x1c, 0x1d, 0x1e, 0x1f
};

static const int UNTRUSTED = FlashAllocation::Header::FLAGS_PROGRAM_UNTRUSTED_MASK;
static const int VERIFIED = FlashAllocation::Header::FLAGS_PROGRAM_VERIFIED_MASK;
static const int HAS_CERTIFICATE = FlashAllocation::Header::FLAGS_PROGRAM_HAS_CERTIFICATE_MASK;
static const int VERDICT_LOG = FlashAllocation::Header::FLAGS_PROGRAM_VERDICT_LOG_MASK;

static const word PROGRAM = FLASH_PAGE_SIZE;
static const word REGION = 4 * FLASH_PAGE_SIZE;

static uint8* memory() { return FlashRegistry::region(0, REGION); }
static uint8* block() { return memory() + PROGRAM; }

// Writes a program page and, after it, a certificate block whose
// certificate has [length] bytes, as an installer does; the bytes after the
// certificate are erased.
static void write_image(word length) {
  EXPECT(FlashRegistry::erase_chunk(0, REGION) == REGION);
  uint8 body[PROGRAM - sizeof(FlashAllocation::Header)];
  for (unsigned i = 0; i < sizeof(body); i++) body[i] = static_cast<uint8>(i * 13 + 1);
  EXPECT(FlashRegistry::write_chunk(body, sizeof(FlashAllocation::Header), sizeof(body)));
  uint32 words[2] = { FlashAllocation::CERTIFICATE_BLOCK_MARKER, static_cast<uint32>(length) };
  EXPECT(FlashRegistry::write_chunk(words, PROGRAM, sizeof(words)));
  uint8* certificate = static_cast<uint8*>(malloc(length));
  for (word i = 0; i < length; i++) certificate[i] = static_cast<uint8>(i * 7 + 5);
  EXPECT(FlashRegistry::write_chunk(certificate, PROGRAM + sizeof(words), length));
  free(certificate);
}

// The commit: the kept block's size (which decides the log) and the header.
static const FlashAllocation* commit(word length, word* kept, int extra_flags = 0) {
  uint8 metadata[FlashAllocation::Header::METADATA_SIZE] = {
    static_cast<uint8>(UNTRUSTED | VERIFIED | HAS_CERTIFICATE | extra_flags), 0, 0, 0, 0
  };
  *kept = FlashAllocation::kept_certificate_block_size(block(), length, memory() + REGION, metadata);
  FlashAllocation::Header header(memory(), FLASH_ALLOCATION_TYPE_PROGRAM, ID, PROGRAM, metadata);
  EXPECT(FlashAllocation::commit(memory(), PROGRAM, &header));
  const FlashAllocation* allocation = FlashRegistry::allocation(0);
  EXPECT(allocation != null);
  return allocation;
}

static uint32* slot(word length, int index) {
  word start = Utils::round_up(8 + length, FlashAllocation::VERDICT_RECORD_SIZE);
  return reinterpret_cast<uint32*>(block() + start + index * FlashAllocation::VERDICT_RECORD_SIZE);
}

static bool is_free(const uint32* words) {
  return words[0] == 0xffffffffu && words[1] == 0xffffffffu && words[2] == 0xffffffffu && words[3] == 0xffffffffu;
}

// Writes a record (FlashAllocation::record_reverification).
static bool write_record(const FlashAllocation* allocation, const char** reason) {
  bool wrote = false;
  return allocation->record_reverification(reason, &wrote);
}

// Puts [words] into a slot as raw memory (as a previous firmware, or a
// cut-short write, left it).
static void put(uint32* slot, uint32 a, uint32 b, uint32 c, uint32 d) {
  slot[0] = a; slot[1] = b; slot[2] = c; slot[3] = d;
}

static void test_log_and_records() {
  const word length = 100;
  write_image(length);
  word kept;
  const FlashAllocation* allocation = commit(length, &kept);
  EXPECT(kept == FLASH_PAGE_SIZE);
  EXPECT(allocation->program_has_verdict_log());
  EXPECT(allocation->size() == PROGRAM + FLASH_PAGE_SIZE);
  EXPECT(allocation->program_verified());
  EXPECT(!allocation->program_reverified());
  const char* reason = "unset";
  EXPECT(write_record(allocation, &reason));
  EXPECT(reason == null);
  EXPECT(allocation->program_reverified());
  uint32 epoch = FlashAllocation::verification_epoch();
  uint32 checksum = allocation->header_checksum();
  uint32* first = slot(length, 0);
  EXPECT(first[0] == epoch && first[1] == ~epoch && first[2] == checksum && first[3] == ~checksum);
  // One write per epoch: a second call finds the record.
  EXPECT(write_record(allocation, &reason));
  EXPECT(is_free(slot(length, 1)));
  // A record of another epoch, or of another header, is not this one's.
  put(first, epoch ^ 1, ~(epoch ^ 1), checksum, ~checksum);
  EXPECT(!allocation->program_reverified());
  put(first, epoch, ~epoch, checksum ^ 1, ~(checksum ^ 1));
  EXPECT(!allocation->program_reverified());
  // ... and the next record goes into the next slot.
  EXPECT(write_record(allocation, &reason));
  EXPECT(allocation->program_reverified());
  uint32* second = slot(length, 1);
  EXPECT(second[0] == epoch && second[3] == ~checksum);
  EXPECT(is_free(slot(length, 2)));
}

// Writes cut short: the record with any nonempty subset of its zero bits
// still set. Never a record, of any epoch or checksum; the slot is skipped.
static void test_cut_short() {
  const word length = 333;
  srand(17);
  for (int trial = 0; trial < 2000; trial++) {
    write_image(length);
    word kept;
    const FlashAllocation* allocation = commit(length, &kept);
    EXPECT(allocation->program_has_verdict_log());
    uint32 epoch = FlashAllocation::verification_epoch();
    uint32 checksum = allocation->header_checksum();
    uint32 record[4] = { epoch, ~epoch, checksum, ~checksum };
    uint32 torn[4];
    bool cut = false;
    do {
      for (int i = 0; i < 4; i++) {
        // Few or many bits left set, in one word or in all.
        uint32 left = static_cast<uint32>(rand()) ^ (static_cast<uint32>(rand()) << 16);
        if (trial % 3 == 0) left &= static_cast<uint32>(rand()) & static_cast<uint32>(rand());
        if (trial % 5 == 0 && i != trial % 4) left = 0;
        torn[i] = record[i] | (left & ~record[i]);
        if (torn[i] != record[i]) cut = true;
      }
    } while (!cut);
    uint32* first = slot(length, 0);
    put(first, torn[0], torn[1], torn[2], torn[3]);
    EXPECT(!(torn[1] == ~torn[0] && torn[3] == ~torn[2]));
    EXPECT(!allocation->program_reverified());
    const char* reason = null;
    EXPECT(write_record(allocation, &reason));
    EXPECT(allocation->program_reverified());
    uint32* second = slot(length, 1);
    EXPECT(memcmp(second, record, sizeof(record)) == 0);
    if (failures > 0) return;
  }
}

static void test_full_log() {
  // The certificate fills the page but 64 bytes: four slots.
  const word length = FLASH_PAGE_SIZE - 8 - 4 * FlashAllocation::VERDICT_RECORD_SIZE;
  write_image(length);
  word kept;
  const FlashAllocation* allocation = commit(length, &kept);
  EXPECT(kept == FLASH_PAGE_SIZE);
  EXPECT(allocation->program_has_verdict_log());
  uint32 epoch = FlashAllocation::verification_epoch();
  uint32 checksum = allocation->header_checksum();
  for (int i = 0; i < 4; i++) {
    uint32 other = epoch ^ (i + 1);
    put(slot(length, i), other, ~other, checksum, ~checksum);
  }
  const char* reason = null;
  EXPECT(!write_record(allocation, &reason));
  EXPECT(reason != null && strcmp(reason, "the verdict log is full") == 0);
  EXPECT(!allocation->program_reverified());
}

static void test_no_log_at_commit() {
  uint32 epoch = FlashAllocation::verification_epoch();
  // A log that is not erased when the image is committed (an image that
  // brings a record along, or the zero padding of an older toolchain): no
  // log, and the record it brought is never taken.
  const word length = 100;
  write_image(length);
  uint32 forged[4] = { epoch, ~epoch, 0, 0xffffffffu };
  EXPECT(FlashRegistry::write_chunk(forged, PROGRAM + Utils::round_up(8 + length, 16), sizeof(forged)));
  word kept;
  const FlashAllocation* allocation = commit(length, &kept);
  EXPECT(kept == FLASH_PAGE_SIZE);
  EXPECT(!allocation->program_has_verdict_log());
  EXPECT(!allocation->program_reverified());
  const char* reason = null;
  EXPECT(!write_record(allocation, &reason));
  EXPECT(reason != null && strcmp(reason, "the image has no verdict log") == 0);
  // Its block is still kept and found.
  const uint8* certificate = null;
  word certificate_length = 0;
  EXPECT(allocation->program_certificate_size(&certificate, &certificate_length) == FLASH_PAGE_SIZE);
  EXPECT(certificate_length == length);

  // One byte of the log not erased is enough.
  write_image(length);
  uint8 zero = 0;
  word last = PROGRAM + FLASH_PAGE_SIZE - 1;
  EXPECT(FlashRegistry::write_chunk(&zero, last, 1));
  allocation = commit(length, &kept);
  EXPECT(!allocation->program_has_verdict_log());

  // The installer's metadata cannot set the bit: the commit decides.
  write_image(length);
  EXPECT(FlashRegistry::write_chunk(&zero, last, 1));
  allocation = commit(length, &kept, VERDICT_LOG);
  EXPECT(!allocation->program_has_verdict_log());

  // The log lies in the block's pages: a certificate that ends 16 bytes
  // before the page's end leaves one slot; one that ends in the last 15
  // bytes leaves none, and the image gets no log, even if an erased page
  // follows in the image's bytes (the log never adds a page: firmware of
  // d5a355134..4ba75b7be counts 8 + length bytes rounded up to a page and
  // may give a further page to another image after a rollback).
  const word tight = FLASH_PAGE_SIZE - 8 - 16;
  write_image(tight);
  uint8 metadata[FlashAllocation::Header::METADATA_SIZE] = {
    static_cast<uint8>(UNTRUSTED | VERIFIED | HAS_CERTIFICATE), 0, 0, 0, 0
  };
  kept = FlashAllocation::kept_certificate_block_size(block(), tight, block() + FLASH_PAGE_SIZE, metadata);
  EXPECT(kept == FLASH_PAGE_SIZE);
  EXPECT((metadata[0] & VERDICT_LOG) != 0);
  const word tighter = FLASH_PAGE_SIZE - 8 - 15;
  write_image(tighter);
  kept = FlashAllocation::kept_certificate_block_size(block(), tighter, block() + FLASH_PAGE_SIZE, metadata);
  EXPECT(kept == FLASH_PAGE_SIZE);
  EXPECT((metadata[0] & VERDICT_LOG) == 0);
  kept = FlashAllocation::kept_certificate_block_size(block(), tighter, block() + 2 * FLASH_PAGE_SIZE, metadata);
  EXPECT(kept == FLASH_PAGE_SIZE);
  EXPECT((metadata[0] & VERDICT_LOG) == 0);
  // The block's size does not depend on the log, for every length.
  for (word length = 0; length < 3 * FLASH_PAGE_SIZE; length++) {
    if (FlashAllocation::certificate_block_size(length) != Utils::round_up(8 + length, FLASH_PAGE_SIZE)) {
      EXPECT(false);
      break;
    }
  }
}

}  // namespace toit

int main(int argc, char** argv) {
  // An anonymous registry (src/flash_registry_posix.cc), not a file.
  unsetenv("TOIT_FLASH_REGISTRY_FILE");
  toit::OS::set_up();
  toit::FlashRegistry::set_up();
  toit::test_log_and_records();
  toit::test_cut_short();
  toit::test_full_log();
  toit::test_no_log_at_commit();
  toit::FlashRegistry::tear_down();
  if (toit::failures != 0) {
    printf("verdict-log-test: %d failures\n", toit::failures);
    return 1;
  }
  printf("verdict-log-test OK\n");
  return 0;
}
