// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

// The verdict cache of the flash registry (FlashRegistry::is_verified,
// src/flash_registry.h): a cached verdict holds for the allocation that was
// verified, not for whatever occupies its place later.
//
//   * An entry is bound to the allocation's header checksum: another image
//     at the same offset with the same size, written by a path that does not
//     clear the cache, misses it. (Before 2026-12-29 the key was the range
//     alone and such an image was taken as verified.)
//   * write_chunk and erase_chunk clear the entries they overlap, and only
//     those.
//   * A verdict computed while the flash was written is not recorded
//     (verified_generation).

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

static const word PAGES = 2;
static const word SIZE = PAGES * FLASH_PAGE_SIZE;

static const uint8 ID_A[UUID_SIZE] = {
  0x10, 0x11, 0x12, 0x13, 0x14, 0x15, 0x16, 0x17, 0x18, 0x19, 0x1a, 0x1b, 0x1c, 0x1d, 0x1e, 0x1f
};
static const uint8 ID_B[UUID_SIZE] = {
  0x20, 0x21, 0x22, 0x23, 0x24, 0x25, 0x26, 0x27, 0x28, 0x29, 0x2a, 0x2b, 0x2c, 0x2d, 0x2e, 0x2f
};

// The bytes of a program's header, as the VM writes it at [offset].
static FlashAllocation::Header header_at(word offset, const uint8* id) {
  uint8 metadata[FlashAllocation::Header::METADATA_SIZE] = { 0, 0, 0, 0, 0 };
  return FlashAllocation::Header(FlashRegistry::region(offset, SIZE), FLASH_ALLOCATION_TYPE_PROGRAM,
                                 id, SIZE, metadata);
}

// Installs a program at [offset] the way the VM does: the pages are erased,
// the body is written, the header last (FlashAllocation::commit).
static const FlashAllocation* install(word offset, const uint8* id, uint8 fill) {
  EXPECT(FlashRegistry::erase_chunk(offset, SIZE) == SIZE);
  uint8 body[SIZE - sizeof(FlashAllocation::Header)];
  memset(body, fill, sizeof(body));
  EXPECT(FlashRegistry::write_chunk(body, offset + sizeof(FlashAllocation::Header), sizeof(body)));
  FlashAllocation::Header header = header_at(offset, id);
  uint8* memory = FlashRegistry::region(offset, SIZE);
  EXPECT(FlashAllocation::commit(memory, SIZE, &header));
  const FlashAllocation* allocation = FlashRegistry::allocation(offset);
  EXPECT(allocation != null);
  return allocation;
}

static void verify(const FlashAllocation* allocation) {
  FlashRegistry::set_verified(allocation, FlashRegistry::verified_generation());
}

static void test_swapped_image() {
  const FlashAllocation* a = install(0, ID_A, 0x5a);
  verify(a);
  EXPECT(FlashRegistry::is_verified(a));
  // Another image at the same place with the same size, written past the
  // registry's write paths (as the ESP32's partition-region primitives
  // could, before they cleared the cache; or any writer the cache does not
  // know of): its header differs, so the entry does not apply to it.
  uint8* memory = FlashRegistry::region(0, SIZE);
  memset(memory + sizeof(FlashAllocation::Header), 0xa5, SIZE - sizeof(FlashAllocation::Header));
  FlashAllocation::Header other = header_at(0, ID_B);
  memcpy(memory, &other, sizeof(other));
  const FlashAllocation* b = FlashRegistry::allocation(0);
  EXPECT(b != null);
  EXPECT(b != null && b->size() == SIZE);
  EXPECT(b != null && memcmp(b->id(), ID_B, UUID_SIZE) == 0);
  EXPECT(b != null && !FlashRegistry::is_verified(b));
}

static void test_write_paths_clear() {
  const FlashAllocation* a = install(0, ID_A, 0x5a);
  const FlashAllocation* c = install(4 * FLASH_PAGE_SIZE, ID_B, 0x3c);
  verify(a);
  verify(c);
  EXPECT(FlashRegistry::is_verified(a));
  EXPECT(FlashRegistry::is_verified(c));
  // A write into a's program bytes (its header stays as it is) clears a's
  // entry and keeps c's.
  uint8 zero = 0;
  EXPECT(FlashRegistry::write_chunk(&zero, SIZE - 1, 1));
  EXPECT(!FlashRegistry::is_verified(a));
  EXPECT(FlashRegistry::is_verified(c));
  // An erase of c's second page clears c's entry.
  EXPECT(FlashRegistry::erase_chunk(5 * FLASH_PAGE_SIZE, FLASH_PAGE_SIZE) == FLASH_PAGE_SIZE);
  EXPECT(!FlashRegistry::is_verified(c));
  // A whole uninstall and reinstall at the same place: a fresh image needs
  // a fresh verdict.
  a = install(0, ID_A, 0x5a);
  verify(a);
  EXPECT(FlashRegistry::is_verified(a));
  EXPECT(FlashRegistry::erase_chunk(0, FLASH_PAGE_SIZE) == FLASH_PAGE_SIZE);
  a = install(0, ID_A, 0x77);
  EXPECT(!FlashRegistry::is_verified(a));
}

static void test_write_during_verification() {
  const FlashAllocation* a = install(0, ID_A, 0x5a);
  uword generation = FlashRegistry::verified_generation();
  // Another process writes the flash while the verifier reads a's bytes.
  uint8 zero = 0;
  EXPECT(FlashRegistry::write_chunk(&zero, 8 * FLASH_PAGE_SIZE, 1));
  FlashRegistry::set_verified(a, generation);
  EXPECT(!FlashRegistry::is_verified(a));
  // Without a write in between, the verdict is recorded.
  FlashRegistry::set_verified(a, FlashRegistry::verified_generation());
  EXPECT(FlashRegistry::is_verified(a));
}

// A rejected re-verification is remembered for the boot like an accepted
// one: one entry per allocation, cleared by a write of its flash.
static void test_rejected() {
  const FlashAllocation* a = install(0, ID_A, 0x5a);
  EXPECT(!FlashRegistry::is_rejected(a));
  EXPECT(FlashRegistry::set_rejected(a, FlashRegistry::verified_generation()));
  EXPECT(FlashRegistry::is_rejected(a));
  EXPECT(!FlashRegistry::is_verified(a));
  // Not across a write during the verification.
  uword generation = FlashRegistry::verified_generation();
  uint8 zero = 0;
  EXPECT(FlashRegistry::write_chunk(&zero, 8 * FLASH_PAGE_SIZE, 1));
  EXPECT(!FlashRegistry::set_rejected(a, generation));
  // An accepting entry replaces it, and the other way round.
  EXPECT(FlashRegistry::set_verified(a, FlashRegistry::verified_generation()));
  EXPECT(FlashRegistry::is_verified(a) && !FlashRegistry::is_rejected(a));
  EXPECT(FlashRegistry::set_rejected(a, FlashRegistry::verified_generation()));
  EXPECT(!FlashRegistry::is_verified(a) && FlashRegistry::is_rejected(a));
  // A write of a's flash clears it.
  EXPECT(FlashRegistry::write_chunk(&zero, FLASH_PAGE_SIZE - 1, 1));
  EXPECT(!FlashRegistry::is_rejected(a));
}

}  // namespace toit

int main(int argc, char** argv) {
  // An anonymous registry (src/flash_registry_posix.cc), not a file.
  unsetenv("TOIT_FLASH_REGISTRY_FILE");
  toit::OS::set_up();
  toit::FlashRegistry::set_up();
  toit::test_swapped_image();
  toit::test_write_paths_clear();
  toit::test_write_during_verification();
  toit::test_rejected();
  toit::FlashRegistry::tear_down();
  if (toit::failures != 0) {
    printf("verdict-cache-test: %d failures\n", toit::failures);
    return 1;
  }
  printf("verdict-cache-test OK\n");
  return 0;
}
