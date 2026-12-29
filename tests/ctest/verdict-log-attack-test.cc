// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

// Attacks on the verdict log (src/flash_allocation.h,
// FLAGS_PROGRAM_VERDICT_LOG_MASK) found by the review of fix/epoch-raw-bytes
// (2026-12-29), kept as regression tests. Each attack tries to make a
// firmware take a record that no VM wrote after verifying the program; the
// test fails if one works.
//
//   * Downgrade: a firmware of d5a355134..4ba75b7be counts 8 + length bytes
//     rounded up to a page for a kept certificate block. After a rollback to
//     it, the page after that is a hole, and an image installed there puts
//     bytes its author chose where a later firmware would look for records
//     if the log reached into that page. The log never does.
//   * A record write that fails (a flash error; an encrypted registry): the
//     verdict is kept for the boot (the write's own clearing of the verdict
//     cache does not drop it), so the next start does not verify again and
//     use up another slot. (Not an attack: the review's case 3.)
//   * A verdict computed while the flash was written is kept nowhere: not in
//     the log either.
//   * The verdict cache's binding for an image without the verdict bit (an
//     image started untrusted without the flag): another program with the
//     same header at the same place, written past the cache's clearing,
//     does not take the entry. (Defense in depth: every write path clears.)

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

static void attack(const char* name, bool works) {
  printf("%s: %s\n", name, works ? "ATTACK WORKS" : "attack fails");
  if (works) failures++;
}

static const uint8 ID[UUID_SIZE] = {
  0x20, 0x21, 0x22, 0x23, 0x24, 0x25, 0x26, 0x27, 0x28, 0x29, 0x2a, 0x2b, 0x2c, 0x2d, 0x2e, 0x2f
};

static const int UNTRUSTED = FlashAllocation::Header::FLAGS_PROGRAM_UNTRUSTED_MASK;
static const int VERIFIED = FlashAllocation::Header::FLAGS_PROGRAM_VERIFIED_MASK;
static const int HAS_CERTIFICATE = FlashAllocation::Header::FLAGS_PROGRAM_HAS_CERTIFICATE_MASK;

static const word PROGRAM = FLASH_PAGE_SIZE;
static const word REGION = 6 * FLASH_PAGE_SIZE;

static uint8* memory() { return FlashRegistry::region(0, REGION); }
static uint8* block() { return memory() + PROGRAM; }

// The size a firmware of d5a355134..4ba75b7be keeps for a certificate block
// (src/resources/image.cc and src/primitive_flash_registry.cc at 4ba75b7be).
static word old_block_size(word length) {
  return Utils::round_up(length + 8, FLASH_PAGE_SIZE);
}

// A program page and a certificate block of [length] certificate bytes,
// erased after the certificate, as an installer writes them.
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

// The commit of this firmware (writer_commit): install_verdict's flags,
// then kept_certificate_block_size decides the log.
static const FlashAllocation* commit(word length, word* kept) {
  uint8 metadata[FlashAllocation::Header::METADATA_SIZE] = {
    static_cast<uint8>(UNTRUSTED | VERIFIED | HAS_CERTIFICATE), 0, 0, 0, 0
  };
  *kept = FlashAllocation::kept_certificate_block_size(block(), length, memory() + REGION, metadata);
  FlashAllocation::Header header(memory(), FLASH_ALLOCATION_TYPE_PROGRAM, ID, PROGRAM, metadata);
  EXPECT(FlashAllocation::commit(memory(), PROGRAM, &header));
  return FlashRegistry::allocation(0);
}

static void put_record(uint8* where, uint32 epoch, uint32 checksum) {
  uint32 record[4] = { epoch, ~epoch, checksum, ~checksum };
  memcpy(where, record, sizeof(record));
}

// After a rollback to a firmware of d5a355134..4ba75b7be, image Y takes the
// first page after the block as that firmware counts it: Y's header and
// bytes its author chose, here records for the epoch of the firmware the
// device is updated to next (this test's firmware plays it) and X's header
// checksum.
static void install_y_after(word length, uint32 checksum) {
  word y = PROGRAM + old_block_size(length);
  EXPECT(FlashRegistry::erase_chunk(y, FLASH_PAGE_SIZE) == FLASH_PAGE_SIZE);
  uint8 page[FLASH_PAGE_SIZE];
  for (int i = 0; i < FLASH_PAGE_SIZE; i++) page[i] = static_cast<uint8>(i * 31 + 7);
  for (int at = 48; at + 16 <= FLASH_PAGE_SIZE; at += 16) {
    put_record(page + at, FlashAllocation::verification_epoch(), checksum);
  }
  EXPECT(FlashRegistry::write_chunk(page, y, FLASH_PAGE_SIZE));
}

static void test_downgrade() {
  // The certificate fills its page: the log would lie wholly in the next
  // page. (Review case 1a.)
  word length = FLASH_PAGE_SIZE - 8;
  write_image(length);
  word kept;
  const FlashAllocation* x = commit(length, &kept);
  EXPECT(kept == old_block_size(length));
  install_y_after(length, x->header_checksum());
  attack("downgrade (log in a page the old firmware freed)", x->program_reverified());

  // The log starts in the certificate's page, whose one slot holds a record
  // of an earlier firmware (another epoch), and would go on in the next
  // page. (Review case 1b.)
  length = FLASH_PAGE_SIZE - 8 - 16;
  write_image(length);
  x = commit(length, &kept);
  EXPECT(kept == old_block_size(length));
  uint32 checksum = x->header_checksum();
  uint32 earlier = FlashAllocation::verification_epoch() ^ 0x5a5a5a5a;
  uint32 earlier_record[4] = { earlier, ~earlier, checksum, ~checksum };
  EXPECT(FlashRegistry::write_chunk(earlier_record, PROGRAM + FLASH_PAGE_SIZE - 16, 16));
  install_y_after(length, checksum);
  attack("downgrade (log spills into a page the old firmware freed)", x->program_reverified());

  // Every length near a page end, in the first three pages: the kept block
  // is what the old firmware counts, and nothing after it is read.
  int works = 0;
  for (int page = 1; page <= 3; page++) {
    for (word end = page * FLASH_PAGE_SIZE - 100; end <= page * FLASH_PAGE_SIZE; end++) {
      length = end - 8;
      write_image(length);
      x = commit(length, &kept);
      if (kept != old_block_size(length)) works++;
      checksum = x->header_checksum();
      // Fill the log's slots with records of another epoch, so that a scan
      // goes on to the end of the log.
      for (word at = Utils::round_up(8 + length, 16); at + 16 <= kept; at += 16) {
        uint32 other = FlashAllocation::verification_epoch() ^ 0x0f0f0f0f;
        uint32 record[4] = { other, ~other, checksum, ~checksum };
        EXPECT(FlashRegistry::write_chunk(record, PROGRAM + at, 16));
      }
      install_y_after(length, checksum);
      if (x->program_reverified()) works++;
    }
  }
  attack("downgrade (certificates ending within 100 bytes of a page end)", works != 0);
}

static void test_failed_write() {
  const word length = 200;
  write_image(length);
  word kept;
  const FlashAllocation* x = commit(length, &kept);
  EXPECT(x->program_has_verdict_log());
  // PRIMITIVE(spawn): the generation before the verification ...
  uword generation = FlashRegistry::verified_generation();
  // ... the verification accepts, and the record's write fails.
  FlashRegistry::fail_writes_for_testing(1);
  const char* reason = null;
  FlashAllocation::ReverificationKept kept_where = x->keep_reverification(generation, &reason);
  EXPECT(kept_where == FlashAllocation::KEPT_FOR_BOOT);
  EXPECT(reason != null && strcmp(reason, "the flash write failed") == 0);
  bool cached = FlashRegistry::is_verified(x);
  printf("failed record write: the verdict %s kept for the boot\n", cached ? "is" : "is NOT");
  EXPECT(cached);
  EXPECT(x->reverification() == FlashAllocation::REVERIFICATION_NOT_APPLICABLE);
}

static void test_write_during_verification() {
  const word length = 300;
  write_image(length);
  word kept;
  const FlashAllocation* x = commit(length, &kept);
  EXPECT(x->program_has_verdict_log());
  uword generation = FlashRegistry::verified_generation();
  // Another write of the registry while the program is verified.
  uint8 zero = 0;
  EXPECT(FlashRegistry::write_chunk(&zero, REGION - 1, 1));
  const char* reason = null;
  EXPECT(x->keep_reverification(generation, &reason) == FlashAllocation::KEPT_NOT);
  bool recorded = x->program_reverified();
  printf("write during the verification: the verdict %s recorded\n", recorded ? "IS" : "is not");
  EXPECT(!recorded);
  EXPECT(!FlashRegistry::is_verified(x));
}

static void test_cache_binds_program() {
  write_image(100);
  uint8 metadata[FlashAllocation::Header::METADATA_SIZE] = { 0, 0, 0, 0, 0 };
  FlashAllocation::Header header(memory(), FLASH_ALLOCATION_TYPE_PROGRAM, ID, PROGRAM, metadata);
  EXPECT(FlashAllocation::commit(memory(), PROGRAM, &header));
  const FlashAllocation* a = FlashRegistry::allocation(0);
  uint32 first = a->header_checksum();
  EXPECT(FlashRegistry::set_verified(a, FlashRegistry::verified_generation()));
  EXPECT(FlashRegistry::is_verified(a));
  // Another program with the same header at the same place, written past
  // the clearing (here: the memory directly).
  memory()[PROGRAM - 1] ^= 0xff;
  memory()[sizeof(FlashAllocation::Header) + 5] ^= 0xff;
  EXPECT(a->is_valid());
  EXPECT(a->header_checksum() == first);
  attack("cache: another program, same header, no verdict bit", FlashRegistry::is_verified(a));
}

}  // namespace toit

int main(int argc, char** argv) {
  // An anonymous registry (src/flash_registry_posix.cc), not a file.
  unsetenv("TOIT_FLASH_REGISTRY_FILE");
  toit::OS::set_up();
  toit::FlashRegistry::set_up();
  toit::test_downgrade();
  toit::test_failed_write();
  toit::test_write_during_verification();
  toit::test_cache_binds_program();
  toit::FlashRegistry::tear_down();
  if (toit::failures != 0) {
    printf("verdict-log-attack-test: %d failures\n", toit::failures);
    return 1;
  }
  printf("verdict-log-attack-test OK\n");
  return 0;
}
