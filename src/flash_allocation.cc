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

#include "flash_registry.h"
#include "flash_allocation.h"
#include "embedded_data.h"
#include "uuid.h"

namespace toit {

// Flash allocations that only contain data can be tagged with
// the special constructed UUID. This allows future versions
// of the SDK to continue to read those allocations as long as
// the Header::FORMAT_VERSION hasn't changed.
static const uint8 DATA_UUID[UUID_SIZE] = {
  0x3d,
  0x29 ^ FlashAllocation::Header::FORMAT_VERSION,
  0x85, 0x96, 0x63, 0x7f, 0x43, 0x9c,
  0xb6, 0x51, 0x90, 0xfd, 0xcb, 0xc0, 0xdf, 0x9a
};

static void initialize(void* dst, const void* src, size_t size) {
  if (src != null) {
    memcpy(dst, src, size);
  } else {
    memset(dst, 0, size);
  }
}

uint32 FlashAllocation::Header::compute_checksum(const void* memory) const {
  // The checksum covers the virtual address of the allocation. This
  // is useful if the allocation contains relocated pointers to parts
  // of itself. In that case, those pointers are only correct if the
  // allocation is always access from the same virtual memory address.
  // We don't need to do that for data as it doesn't have pointers in it.
  uint32 initial = (type_ == FLASH_ALLOCATION_TYPE_REGION)
      ? FORMAT_MARKER
      : Utils::crc32(FORMAT_MARKER, reinterpret_cast<uint8*>(&memory), sizeof(memory));
  // The rest of the header is also covered. This gives a much
  // stronger header validation check and reduces the risk of
  // accidentally treating garbage in the flash as allocations.
  uint32 crc = Utils::crc32(initial, id_, sizeof(Header) - offsetof(Header, id_));
  // A program with the install-time verdict: the program's bytes after the
  // header (the whole allocation without the appended assets) are covered
  // too, which binds the verdict to the bytes that were verified.
  if (has_verdict_bit()) {
    word size = size_in_pages_ << FLASH_PAGE_SIZE_LOG2;
    crc = Utils::crc32(crc, reinterpret_cast<const uint8*>(memory) + sizeof(Header), size - sizeof(Header));
  }
  return crc;
}

FlashAllocation::Header::Header(const void* memory,
                                uint8 type,
                                const uint8* id,
                                word size,
                                const uint8* metadata) {
  marker_ = FORMAT_MARKER;
  initialize(id_, id, sizeof(id_));
  initialize(metadata_, metadata, sizeof(metadata_));
  ASSERT(Utils::is_aligned(size, FLASH_PAGE_SIZE));
  type_ = type;
  size_in_pages_ = static_cast<uint16>(Utils::round_up(size, FLASH_PAGE_SIZE) >> 12);
  if (type == FLASH_ALLOCATION_TYPE_REGION) {
    memcpy(uuid_, DATA_UUID, sizeof(uuid_));
  } else {
    memcpy(uuid_, EmbeddedData::uuid(), sizeof(uuid_));
  }
  if (has_verdict_bit()) {
    // Only the VM writes headers, and only install_verdict sets the bit: the
    // epoch is this VM's.
    Utils::write_unaligned_uint32_le(&uuid_[UUID_SIZE - EPOCH_SIZE], verification_epoch());
  }
  checksum_ = compute_checksum(memory);
}

uint32 FlashAllocation::verdict_checksum() const {
  if (header_.has_verdict_bit()) return header_.checksum_;
  return Utils::crc32(Header::FORMAT_MARKER, reinterpret_cast<const uint8*>(this),
                      static_cast<size_t>(size_no_assets()));
}

word FlashAllocation::size() const {
  word size = size_no_assets();
  if (is_program()) {
    size += program_assets_size(null, null);
    size += program_certificate_size(null, null);
  }
  return size;
}

bool FlashAllocation::Header::is_valid(bool embedded) const {
  if (marker_ != FORMAT_MARKER || size_in_pages_ == 0) return false;
  if (embedded) {
    // All programs embedded in the binary have a zero checksum.
    if (checksum_ != 0) return false;
  } else {
    uint32 checksum = compute_checksum(this);
    if (checksum_ != checksum) return false;
    if (type_ == FLASH_ALLOCATION_TYPE_REGION) {
      return memcmp(uuid_, DATA_UUID, UUID_SIZE) == 0;
    }
  }
  if (type_ != FLASH_ALLOCATION_TYPE_PROGRAM) return false;
  // A program with the verdict bit has its epoch in the last bytes of uuid_
  // (FLAGS_PROGRAM_VERIFIED_MASK). Embedded programs never get a verdict.
  word compared = (!embedded && has_verdict_bit()) ? UUID_SIZE - EPOCH_SIZE : UUID_SIZE;
  return memcmp(uuid_, EmbeddedData::uuid(), compared) == 0;
}

uint32 FlashAllocation::verification_epoch() {
  // Set for this file by src/CMakeLists.txt (verified/verification-epoch.cmake).
#ifndef TOIT_VERIFICATION_EPOCH
#error "TOIT_VERIFICATION_EPOCH is not defined (src/CMakeLists.txt)"
#endif
  return TOIT_VERIFICATION_EPOCH;
}

uint32 FlashAllocation::program_verdict_epoch() const {
  return Utils::read_unaligned_uint32_le(&header_.uuid_[UUID_SIZE - Header::EPOCH_SIZE]);
}

bool FlashAllocation::program_verified() const {
  // An embedded program (checksum 0, is_valid_embedded) has no verdict: its
  // header comes from the firmware's build, not from install_verdict.
  return program_has_verdict_bit() && header_.checksum_ != 0 && program_verdict_epoch() == verification_epoch();
}

bool FlashAllocation::commit(const void* memory, word size, const Header* header) {
  if (static_cast<unsigned>(size) < sizeof(Header)) return false;
  uint32 offset = FlashRegistry::offset(memory);
  bool success = FlashRegistry::write_chunk(header, offset, sizeof(Header));
  FlashRegistry::flush();
  return success && static_cast<const FlashAllocation*>(memory)->is_valid();
}

bool FlashAllocation::find_certificate_block(const void* block, const void* limit,
                                             const uint8** certificate, word* length) {
  *certificate = null;
  *length = 0;
  uword start = reinterpret_cast<uword>(block);
  uword end = reinterpret_cast<uword>(limit);
  if (start > end || end - start < 2 * sizeof(uint32)) return false;
  const uint32* words = reinterpret_cast<const uint32*>(block);
  if (words[0] != CERTIFICATE_BLOCK_MARKER) return false;
  uword certificate_length = words[1];
  if (certificate_length > end - start - 2 * sizeof(uint32)) return false;
  *certificate = static_cast<const uint8*>(block) + 2 * sizeof(uint32);
  *length = static_cast<word>(certificate_length);
  return true;
}

word FlashAllocation::image_allocation_size(const void* memory, word program_size, const void* limit,
                                            bool* has_assets) {
  *has_assets = false;
  uword program_end = reinterpret_cast<uword>(memory) + program_size;
  uword end = reinterpret_cast<uword>(limit);
  if (program_size < 0 || program_end > end) return -1;
  uword extra = end - program_end;
  if (extra == 0) return program_size;
  if (extra < sizeof(uint32)) return -1;
  // A certificate block right after the program: no assets.
  if (extra >= 2 * sizeof(uint32) &&
      *reinterpret_cast<const uint32*>(program_end) == CERTIFICATE_BLOCK_MARKER) {
    return program_size;
  }
  uword assets_length = *reinterpret_cast<const uint32*>(program_end);
  if (assets_length > extra - sizeof(uint32)) return -1;
  uword padded = Utils::round_up(assets_length + sizeof(uint32), FLASH_PAGE_SIZE);
  if (padded > extra) return -1;
  *has_assets = true;
  return program_size + padded;
}

int FlashAllocation::program_assets_size(uint8** bytes, word* length) const {
  if (!program_has_assets()) return 0;
  uword allocation_address = reinterpret_cast<uword>(this);
  uword assets_address = allocation_address + size_no_assets();
  int assets_length = *reinterpret_cast<uint32*>(assets_address);
  if (bytes) *bytes = reinterpret_cast<uint8*>(assets_address + sizeof(uint32));
  if (length) *length = assets_length;
  return Utils::round_up(assets_length + sizeof(uint32), FLASH_PAGE_SIZE);
}

int FlashAllocation::program_certificate_size(const uint8** certificate, word* length) const {
  if (certificate != null) *certificate = null;
  if (length != null) *length = 0;
  if (!is_program() || !program_has_certificate()) return 0;
  // Addresses are computed as pointers into the allocation and compared as
  // integers (the model checker follows a pointer made by arithmetic on
  // one, verified/cxx/harness/verdict_log.cc).
  const uint8* block = reinterpret_cast<const uint8*>(this) + size_no_assets() + program_assets_size(null, null);
  uword block_address = reinterpret_cast<uword>(block);
  uword limit = FlashRegistry::region_limit(this);
  if (limit != 0 && block_address >= limit) return 0;
  if (limit == 0) {
    const uint32* words = reinterpret_cast<const uint32*>(block);
    if (words[0] != CERTIFICATE_BLOCK_MARKER) return 0;
    uword cert_len = words[1];
    if (cert_len > static_cast<uword>(0x3fffffff)) return 0;
    limit = block_address + Utils::round_up(cert_len + 2 * sizeof(uint32), FLASH_PAGE_SIZE);
  }
  const uint8* cert = null;
  word cert_len = 0;
  if (!find_certificate_block(block, block + (limit - block_address), &cert, &cert_len)) {
    return 0;
  }
  uword padded = static_cast<uword>(certificate_block_size(cert_len));
  if (limit < block_address || padded > limit - block_address) return 0;
  if (certificate != null) *certificate = cert;
  if (length != null) *length = cert_len;
  return static_cast<int>(padded);
}

word FlashAllocation::certificate_block_size(word length) {
  return Utils::round_up(2 * static_cast<word>(sizeof(uint32)) + length, FLASH_PAGE_SIZE);
}

// The first slot of the verdict log of the certificate block at [block]
// whose certificate has [length] bytes.
static const uint8* verdict_log_start(const uint8* block, word length) {
  return block + Utils::round_up(2 * static_cast<word>(sizeof(uint32)) + length,
                                 FlashAllocation::VERDICT_RECORD_SIZE);
}

word FlashAllocation::kept_certificate_block_size(const uint8* block, word length, const void* limit,
                                                  uint8* metadata) {
  metadata[0] &= ~Header::FLAGS_PROGRAM_VERDICT_LOG_MASK;
  // The log never makes the block larger: it lies in the pages every
  // firmware since d5a355134 counts for the block (8 + length bytes rounded
  // up to a page), so a rollback to one of them never gives its bytes to
  // another image (the invariant: format note 18, "The verdict log").
  word size = certificate_block_size(length);
  uword start = reinterpret_cast<uword>(block);
  uword end = reinterpret_cast<uword>(limit);
  if (end < start || static_cast<uword>(size) > end - start) return size;
  const uint8* log_start = verdict_log_start(block, length);
  const uint8* log_end = block + size;
  // At least one slot.
  if (log_start + VERDICT_RECORD_SIZE > log_end) return size;
  // Every byte of the log must be erased: then every record in it is
  // written by a VM, after the commit (FlashAllocation::VERDICT_RECORD_SIZE).
  for (const uint8* p = log_start; p < log_end; p++) {
    if (*p != 0xff) return size;
  }
  metadata[0] |= Header::FLAGS_PROGRAM_VERDICT_LOG_MASK;
  return size;
}

static bool is_free_record(const uint32* words) {
  return words[0] == 0xffffffffu && words[1] == 0xffffffffu &&
         words[2] == 0xffffffffu && words[3] == 0xffffffffu;
}

static bool is_record_of(const uint32* words, uint32 epoch, uint32 checksum) {
  return words[0] == epoch && words[1] == ~epoch && words[2] == checksum && words[3] == ~checksum;
}

bool FlashAllocation::program_reverified() const {
  if (!is_program() || !program_has_verdict_bit() || !program_has_verdict_log()) return false;
  if (FlashRegistry::region_limit(this) == 0) return false;
  const uint8* certificate = null;
  word length = 0;
  word size = program_certificate_size(&certificate, &length);
  if (size == 0) return false;
  const uint8* block = certificate - 2 * sizeof(uint32);
  const uint8* end = block + size;
  uint32 epoch = verification_epoch();
  for (const uint8* slot = verdict_log_start(block, length); slot + VERDICT_RECORD_SIZE <= end; slot += VERDICT_RECORD_SIZE) {
    const uint32* words = reinterpret_cast<const uint32*>(slot);
    // Records are written in order: none follows a free slot.
    if (is_free_record(words)) return false;
    if (is_record_of(words, epoch, header_.checksum_)) return true;
  }
  return false;
}

bool FlashAllocation::record_reverification(const char** reason, bool* wrote) const {
  *reason = null;
  *wrote = false;
  if (!is_program() || !program_has_verdict_bit() || !program_has_verdict_log() ||
      FlashRegistry::region_limit(this) == 0) {
    *reason = "the image has no verdict log";
    return false;
  }
  const uint8* certificate = null;
  word length = 0;
  word size = program_certificate_size(&certificate, &length);
  if (size == 0) {
    *reason = "the image has no verdict log";
    return false;
  }
  const uint8* block = certificate - 2 * sizeof(uint32);
  const uint8* end = block + size;
  uint32 epoch = verification_epoch();
  uint32 checksum = header_.checksum_;
  for (const uint8* slot = verdict_log_start(block, length); slot + VERDICT_RECORD_SIZE <= end; slot += VERDICT_RECORD_SIZE) {
    const uint32* words = reinterpret_cast<const uint32*>(slot);
    if (is_record_of(words, epoch, checksum)) return true;
    // A slot whose write was cut short (or a record of another epoch).
    if (!is_free_record(words)) continue;
    const uint32 record[4] = { epoch, ~epoch, checksum, ~checksum };
    *wrote = true;
    bool written = FlashRegistry::write_chunk(record, FlashRegistry::offset(words), sizeof(record));
    FlashRegistry::flush();
    if (written && is_record_of(words, epoch, checksum)) return true;
    *reason = "the flash write failed";
    return false;
  }
  *reason = "the verdict log is full";
  return false;
}

FlashAllocation::Reverification FlashAllocation::reverification() const {
  if (!is_program() || !program_untrusted() || program_verified() ||
      !program_has_verdict_bit() || !program_has_certificate()) {
    return REVERIFICATION_NOT_APPLICABLE;
  }
  if (FlashRegistry::is_verified(this) || program_reverified()) return REVERIFICATION_ACCEPTED;
  if (FlashRegistry::is_rejected(this)) return REVERIFICATION_REJECTED;
  return REVERIFICATION_NEEDED;
}

bool FlashAllocation::reject_reverification(uword generation) const {
  return FlashRegistry::set_rejected(this, generation);
}

FlashAllocation::ReverificationKept FlashAllocation::keep_reverification(uword generation,
                                                                         const char** reason) const {
  *reason = null;
  // The registry's flash was written while the program was verified: the
  // verdict may be of other bytes. Keep it nowhere (the verdict cache's
  // rule, FlashRegistry::set_verified).
  if (FlashRegistry::verified_generation() != generation) {
    *reason = "the flash was written while the program was verified";
    return KEPT_NOT;
  }
  bool wrote = false;
  if (record_reverification(reason, &wrote)) return KEPT_IN_LOG;
  // The record's own write cleared the verdict cache once
  // (FlashRegistry::write_chunk, clear_verified): a generation one higher is
  // that write's; any other write since makes the cache record nothing.
  uword expected = generation + (wrote ? 1 : 0);
  return FlashRegistry::set_verified(this, expected) ? KEPT_FOR_BOOT : KEPT_NOT;
}

}  // namespace toit
