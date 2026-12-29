// Copyright (C) 2018 Toitware ApS.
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

#pragma once

#include "top.h"
#include "flash_allocation.h"

namespace toit {

class FlashRegistry {
 public:
  static void set_up();
  static void tear_down();

  // Flush the caches before reading.
  static void flush();

  // Find next empty slot.
  static int find_next(word offset, ReservationList::Iterator* reservations);

  // Get a pointer to the memory of an allocation.
  static const FlashAllocation* allocation(word offset);

  // Get a pointer to the memory of a region.
  static uint8* region(word offset, word size) {
    ASSERT(is_allocations_set_up());
    ASSERT(0 <= offset && offset + size <= allocations_size());
    return reinterpret_cast<uint8*>(allocations_memory()) + offset;
  }

  // Flash writing support.
  static bool write_chunk(const void* chunk, word offset, word size);

  // Get the offset from the cursor.
  static word offset(const void* cursor) {
    ASSERT(is_allocations_set_up());
    word offset = Utils::address_distance(allocations_memory(), cursor);
    ASSERT(0 <= offset && offset < allocations_size());
    return offset;
  }

  // Flash erasing support.
  static bool is_erased(word offset, word size);
  static int erase_chunk(word offset, word size);
  static bool erase_flash_registry();

  // Get the size of the allocations area in bytes.
  static int allocations_size();

  // If [pointer] lies inside the flash allocations region, returns the end
  // address of that region; otherwise returns 0.
  static uword region_limit(const void* pointer) {
    if (!is_allocations_set_up()) return 0;
    uword start = reinterpret_cast<uword>(allocations_memory());
    uword end = start + static_cast<uword>(allocations_size());
    uword addr = reinterpret_cast<uword>(pointer);
    return (addr >= start && addr < end) ? end : 0;
  }

  // Verdict cache for untrusted launches (images without the untrusted flag
  // started untrusted, and untrusted images verified again with their kept
  // certificate after a firmware update changed the verification epoch):
  // whether the verifier accepted the program of [allocation] with the
  // untrusted rules since its memory was last written or erased. In RAM, so
  // for this boot only; on every platform.
  //
  // An entry is the allocation's range (offset, size()) and the checksum
  // of the bytes the verdict is about (FlashAllocation::verdict_checksum:
  // header and program). Every path that writes or erases the registry's
  // flash clears the entries that overlap what it writes: write_chunk and erase_chunk
  // (install, uninstall, the registry's region primitives), erase_flash_registry,
  // and the ESP32's partition-region primitives, which write any partition by
  // its flash address (clear_verified_flash_range). The checksum is defense in
  // depth: another header or program at the same place (another image)
  // misses the entry even if a write went past the clearing (up to CRC32
  // collisions, which the writer of the bytes could choose: the clearing is
  // the protection).
  //
  // A verdict is computed on the flash bytes while another process may write
  // them (the partition-region primitives run in the client's process): take
  // [generation] (verified_generation()) before verifying and pass it to
  // set_verified, which records nothing if a write or erase cleared entries
  // since.
  static bool is_verified(const FlashAllocation* allocation);
  static uword verified_generation();
  // Returns whether the entry was recorded.
  static bool set_verified(const FlashAllocation* allocation, uword generation);

  // The cache's rejecting entries: a re-verification after a firmware
  // update (FlashAllocation::keep_reverification) that the verifier
  // rejected, so that later start attempts in this boot do not verify the
  // program again. Cleared like the accepting entries; an allocation has
  // one entry at most.
  static bool is_rejected(const FlashAllocation* allocation);
  static bool set_rejected(const FlashAllocation* allocation, uword generation);

#ifdef TOIT_POSIX
  // Tests only: the next [count] calls of write_chunk clear the verdict
  // cache's entries as always, then fail without writing (as a flash error
  // does on a device).
  static void fail_writes_for_testing(int count);
#endif

  // Clears the verdict cache's entries that overlap [address, address + size)
  // in the flash chip's address space, for writes that do not go through
  // write_chunk or erase_chunk (the ESP32's partition-region primitives).
  // Call it before and after such a write. Does nothing where no such path
  // exists.
  static void clear_verified_flash_range(uword address, uword size);

 private:
  static void clear_verified(word offset, word size);
  static bool allocation_range(const FlashAllocation* allocation, word* offset, word* size);

  static uint8* allocations_memory() { return allocations_memory_; }
  static bool is_allocations_set_up() { return allocations_memory_ != null; }

  static uint8* allocations_memory_;
};

} // namespace toit
