// Copyright (C) 2019 Toitware ApS.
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

#include "linked.h"
#include "utils.h"
#include "uuid.h"

namespace toit {

// Keep in sync with system/flash/allocation.toit.
static const uint8 FLASH_ALLOCATION_TYPE_PROGRAM = 0;
static const uint8 FLASH_ALLOCATION_TYPE_REGION = 1;

static const int FLASH_PAGE_SIZE_LOG2 = 12;
static const int FLASH_PAGE_SIZE = 1 << FLASH_PAGE_SIZE_LOG2;
static const int FLASH_SEGMENT_SIZE = 16;

class FlashAllocation {
 public:
  class __attribute__ ((__packed__)) Header {
   public:
    static const uint8  FORMAT_VERSION = 0;
    static const uint32 FORMAT_MARKER  = 0xdeadface;

    // The bits of the first metadata byte of a program: 0 to 2 are the
    // installer's flags (run at boot, run critical, untrusted; the system
    // process masks a client's flags to them where they enter,
    // system/containers.toit), 3 is set only by the system process
    // (fix/service-identity: its image writer sets it after checking that the
    // image's id is its content id; the VM leaves the bit as given, but the
    // commit primitives, image.writer_commit and flash_registry.allocate, are
    // PRIVILEGED), 4 to 7 only by the VM (below).
    static const int FLAGS_PROGRAM_INSTALLER_MASK = (1 << 3) - 1;
    static const int FLAGS_PROGRAM_HAS_ASSETS_MASK = 1 << 7;
    // Containers from images with this flag always run untrusted
    // (ContainerService.FLAG-UNTRUSTED in lib/system/api/containers.toit).
    static const int FLAGS_PROGRAM_UNTRUSTED_MASK = 1 << 2;
    // The install-time verdict (Phase 5), set only by the VM: the program
    // of an image flagged untrusted was accepted by the format-2 verifier
    // with the untrusted rules when it was committed to flash
    // (primitive flash_registry.allocate). The header checksum of such an
    // allocation also covers the program's bytes (compute_checksum), so the
    // verdict holds exactly for the bytes it was computed on: if they
    // change, the allocation is no longer valid.
    // The verdict holds for the checks that computed it: the header of such
    // an allocation records the verification epoch of the VM that set the
    // bit (verification_epoch()) in the last EPOCH_SIZE bytes of uuid_,
    // where other allocations repeat the system uuid; only the first
    // UUID_SIZE - EPOCH_SIZE bytes of the system uuid are compared then
    // (is_valid). The checksum covers the epoch as every other header byte.
    // A verdict of another epoch is no verdict (program_verified).
    static const int FLAGS_PROGRAM_VERIFIED_MASK = 1 << 6;
    // Set only by the VM (install_verdict), with the verdict bit, when an
    // untrusted program was verified with its shipped certificate: the
    // certificate block is kept in flash after the program and its assets
    // (it is part of the allocation's size()), so a firmware with another
    // verification epoch can verify the program again with it
    // (PRIMITIVE(spawn), src/primitive_programs_registry.cc).
    static const int FLAGS_PROGRAM_HAS_CERTIFICATE_MASK = 1 << 5;
    // Set only by the VM, with FLAGS_PROGRAM_HAS_CERTIFICATE_MASK, when the
    // kept certificate block ends in a verdict log that the VM found erased
    // when it committed the image (kept_certificate_block_size): the
    // records of later firmwares that verified the program again
    // (program_reverified, record_reverification).
    static const int FLAGS_PROGRAM_VERDICT_LOG_MASK = 1 << 4;
    static const unsigned EPOCH_SIZE = 4;
    static const unsigned ID_SIZE = UUID_SIZE;
    static const unsigned METADATA_SIZE = 5;  // Picked for 16 byte alignment.

    Header(const void* memory, uint8 type, const uint8* id, word size, const uint8* metadata);

    const uint8* id() const { return id_; }
    word size() const { return size_in_pages_ << FLASH_PAGE_SIZE_LOG2; }

   private:
    // Data section for the header.
    uint32 marker_;  // Magic marker.
    uint32 checksum_;
    uint8 id_[ID_SIZE];
    uint8 metadata_[METADATA_SIZE];
    uint8 type_;
    uint16 size_in_pages_;
    uint8 uuid_[UUID_SIZE];

    bool is_valid(bool embedded) const;
    // Whether the header carries the verdict bit (and so an epoch).
    bool has_verdict_bit() const {
      return type_ == FLASH_ALLOCATION_TYPE_PROGRAM && (metadata_[0] & FLAGS_PROGRAM_VERIFIED_MASK) != 0;
    }
    uint8 type() const { return type_; }
    const uint8* metadata() const { return metadata_; }
    uint32 compute_checksum(const void* memory) const;

    friend class FlashAllocation;
  };

  // Type tests.
  bool is_program() const { return type() == FLASH_ALLOCATION_TYPE_PROGRAM; }
  bool is_region() const { return type() == FLASH_ALLOCATION_TYPE_REGION; }

  // Simple accessors.
  word size_no_assets() const { return header_.size(); }
  uint8 type() const { return header_.type(); }
  const uint8* id() const { return header_.id(); }
  const uint8* metadata() const { return header_.metadata(); }

  // Get the full size of the allocation. For programs, this includes the assets.
  word size() const;

  // The header's checksum (a record's binding in the verdict log).
  uint32 header_checksum() const { return header_.checksum_; }

  // A checksum of the bytes a verdict is computed on: the header and the
  // program (the allocation without the assets). The header checksum when
  // the header has the verdict bit (it covers the program then), else a
  // CRC32 over those bytes. The verdict cache's binding
  // (FlashRegistry::is_verified).
  uint32 verdict_checksum() const;

  // Check if the allocation is valid.
  bool is_valid() const { return header_.is_valid(false); }
  bool is_valid_embedded() const { return header_.is_valid(true); }

  // Commit an allocation by providing it with the correct header. Returns
  // whether the allocation is valid after the commit.
  // Includes the virtual memory address of the allocation in the checksum
  // just in case the flash is mapped at an incompatible address.
  static bool commit(const void* memory, word size, const Header* header);

  // Get the flags encoded in the first metadata byte. Only valid for programs.
  int program_flags() const { ASSERT(is_program()); return header_.metadata()[0]; }

  // Returns whether the program has appended assets.
  bool program_has_assets() const {
    return (program_flags() & Header::FLAGS_PROGRAM_HAS_ASSETS_MASK) != 0;
  }

  // Whether containers from this image always run untrusted.
  bool program_untrusted() const {
    return (program_flags() & Header::FLAGS_PROGRAM_UNTRUSTED_MASK) != 0;
  }

  // Whether the program carries an install-time verdict of the current
  // verification epoch (see Header::FLAGS_PROGRAM_VERIFIED_MASK). A verdict
  // recorded with another epoch (by a firmware whose install-time checks
  // differ) is no verdict. Meaningful for a valid allocation only: validity
  // checks the bytes the verdict is bound to.
  bool program_verified() const;

  // Whether the program has the verdict bit, of whatever epoch (for the
  // message when program_verified() is false).
  bool program_has_verdict_bit() const { return header_.has_verdict_bit(); }

  // The verification epoch recorded with the verdict bit (if
  // program_has_verdict_bit()).
  uint32 program_verdict_epoch() const;

  // The verification epoch of this VM: it identifies the install-time
  // checks and the interpreter contract they establish. Computed at build
  // time from the sources that define them (verified/verification-epoch.cmake).
  static uint32 verification_epoch();

  // Whether the program has a retained trailing TCB1 certificate block.
  bool program_has_certificate() const {
    return (program_flags() & Header::FLAGS_PROGRAM_HAS_CERTIFICATE_MASK) != 0;
  }

  // Whether the retained certificate block ends in a verdict log.
  bool program_has_verdict_log() const {
    return program_has_certificate() &&
        (program_flags() & Header::FLAGS_PROGRAM_VERDICT_LOG_MASK) != 0;
  }

  // Get the total size of the appended program assets if any.
  int program_assets_size(uint8** bytes, word* length) const;

  // Get the total padded size of the retained trailing TCB1 certificate block,
  // if program_has_certificate() is set and a valid block follows the program
  // (and any assets). Optionally returns the certificate payload.
  int program_certificate_size(const uint8** certificate, word* length) const;

  // The trailing certificate block of a program image (format 2 note 18,
  // verified/spec/format/18-shipped-certificate.md): right after the
  // allocation (program and padded assets), page aligned,
  //   u32 marker "TCB1"   u32 length   certificate   padding to a page.
  // The marker is larger than any assets length, so a block right after the
  // program is told apart from assets. The installer verifies the program
  // with it before the header is written. For a program verified with it
  // (FLAGS_PROGRAM_HAS_CERTIFICATE_MASK) the block's pages are kept; else
  // they are erased.
  static const uint32 CERTIFICATE_BLOCK_MARKER = 0x31424354;  // "TCB1".

  // The verdict log at the end of a kept certificate block
  // (FLAGS_PROGRAM_VERDICT_LOG_MASK): from the first 16-byte boundary after
  // the certificate to the end of the block's last page, slots of
  // VERDICT_RECORD_SIZE bytes, filled in order. A record is four u32s,
  //   epoch   ~epoch   checksum   ~checksum
  // where epoch is the verification epoch of a firmware that verified the
  // program again with the certificate and checksum is the allocation's
  // header checksum. Flash writes only clear bits, so a record whose write
  // was cut short has a word that is not the complement of its pair: it is
  // no record, and its slot is skipped. A slot with all bits set is free.
  // The VM commits the bit only if the whole log was erased and holds at
  // least one slot, and only the VM writes the registry's flash afterwards,
  // so every record was written by a firmware after it verified the
  // program, under three conditions (format note 18, "The verdict log's
  // bytes"):
  //   C1: the log's bytes stay the image's: the log never adds a page to
  //       the block, so every firmware since d5a355134 counts it in the
  //       allocation;
  //   C3: no installer sets the bit: the system process masks a client's
  //       flags to bits 0-2 (system/containers.toit); firmware from
  //       d5a355134 up to 2026-12-29 did not, so an image it installed may
  //       carry an installer's bit 4 and records the installer wrote (D4);
  //   D2: the registry's flash is not encrypted (the shipped sdkconfig
  //       leaves flash encryption off, so the partition table's `encrypted`
  //       flag is ignored).
  // The decision code is model-checked under them
  // (verified/cxx/harness/verdict_log.cc). The image's shipped padding is
  // erased (0xff) up to the block's page end (tools/snapshot_to_image.toit);
  // an image whose padding is not erased (an older toolchain's zeros) gets
  // no log. The log is outside the bytes the header checksum covers.
  static const int VERDICT_RECORD_SIZE = 16;

  // The size of a certificate block whose certificate has [length] bytes,
  // with or without a verdict log: 8 + [length] bytes rounded up to a page
  // (what every firmware since d5a355134 keeps).
  static word certificate_block_size(word length);

  // At commit, for a program whose install_verdict set
  // FLAGS_PROGRAM_HAS_CERTIFICATE_MASK in [metadata]: the size of the
  // certificate block at [block] to keep (the certificate has [length]
  // bytes; the image's bytes end at [limit]): certificate_block_size.
  // Sets FLAGS_PROGRAM_VERDICT_LOG_MASK in [metadata] if the block fits
  // below [limit] and its log has a slot and is erased, and clears it
  // otherwise.
  static word kept_certificate_block_size(const uint8* block, word length, const void* limit,
                                          uint8* metadata);

  // Whether the verdict log holds a record of this VM's verification epoch
  // for this allocation: a firmware with this epoch verified the program
  // again (the record is then as good as program_verified()). Meaningful
  // for a valid allocation with the verdict bit only.
  bool program_reverified() const;

  // After this VM verified the program again with its kept certificate:
  // writes a record of this VM's epoch into the first free slot of the
  // verdict log, unless one is there. Returns whether the log holds such a
  // record afterwards; false without a log, when the log is full or when
  // the write failed. Sets [reason] to why not, and [wrote] to whether it
  // called FlashRegistry::write_chunk (once at most).
  bool record_reverification(const char** reason, bool* wrote) const;

  // The re-verification of an untrusted program after a firmware update
  // changed the verification epoch (format note 18, step 5; the decision
  // of PRIMITIVE(spawn), kept here, an input of the verification epoch).
  enum Reverification {
    // Not an image flagged untrusted with a verdict of another epoch and a
    // kept certificate block: the caller's other checks decide.
    REVERIFICATION_NOT_APPLICABLE,
    // A record of this VM's epoch in the log (program_reverified) or the
    // verdict cache's entry (FlashRegistry::is_verified): as good as
    // program_verified().
    REVERIFICATION_ACCEPTED,
    // The verifier rejected the program in this boot (reject_reverification,
    // the verdict cache's rejecting entry): refuse it without verifying.
    REVERIFICATION_REJECTED,
    // Verify the program again with its kept certificate
    // (V2Verifier::verify_installed), then call keep_reverification.
    REVERIFICATION_NEEDED,
  };
  Reverification reverification() const;

  // How keep_reverification kept a verdict.
  enum ReverificationKept {
    KEPT_IN_LOG,    // A record in the verdict log: for later boots too.
    KEPT_FOR_BOOT,  // The verdict cache's entry: this boot only.
    KEPT_NOT,       // Not kept: the next start verifies again.
  };

  // After this VM accepted the program with its kept certificate
  // (REVERIFICATION_NEEDED), with [generation] the verdict cache's
  // generation (FlashRegistry::verified_generation) taken before the
  // verification: keeps the verdict. Nothing is kept if the registry's
  // flash was written meanwhile (the verdict may be of other bytes).
  // Otherwise the verdict is recorded in the log, or, if that fails, in
  // the verdict cache for this boot. Sets [reason] to why it is not in the
  // log.
  ReverificationKept keep_reverification(uword generation, const char** reason) const;

  // After this VM's verifier rejected the program with its kept
  // certificate (not for want of memory), with [generation] as for
  // keep_reverification: remembers the rejection for this boot (the
  // verdict cache's rejecting entry), unless the flash was written
  // meanwhile. Returns whether it is remembered.
  bool reject_reverification(uword generation) const;

  // Finds the certificate block at [block] if the bytes up to [limit] hold
  // one: sets [certificate] and [length] to the certificate's bytes and
  // returns true. Every read stays below [limit].
  static bool find_certificate_block(const void* block, const void* limit,
                                     const uint8** certificate, word* length);

  // The size of a program image's allocation with its assets, from the
  // program's size (page aligned, the header's size) and the image bytes
  // at [memory] up to [limit] (the reservation): the assets, if the image
  // has some, follow the program as a u32 length and the bytes, padded to
  // a page. Sets [has_assets]. Returns -1 if the assets do not fit.
  static word image_allocation_size(const void* memory, word program_size, const void* limit,
                                    bool* has_assets);

 protected:
  FlashAllocation(const uint8* id, word size) : header_(0, FLASH_ALLOCATION_TYPE_PROGRAM, id, size, null) {}

 private:
  Header header_;
};

class Reservation;
typedef LinkedList<Reservation> ReservationList;
class Reservation : public ReservationList::Element {
 public:
  Reservation(word offset, word size) : offset_(offset), size_(size) {}

  word left() const { return offset_; }
  word right() const { return offset_ + size_; }
  word size() const { return size_; }

 private:
  word offset_;
  word size_;
};

class RegionGrant;
typedef LinkedList<RegionGrant> RegionGrantList;
class RegionGrant : public RegionGrantList::Element {
 public:
  RegionGrant(int client, int handle, uword offset, uword size, bool writable)
      : client_(client), handle_(handle), offset_(offset), size_(size), writable_(writable) {}

  int client() const { return client_; }
  int handle() const { return handle_; }
  uword offset() const { return offset_; }
  uword size() const { return size_; }
  bool writable() const { return writable_; }

 private:
  int client_;
  int handle_;
  uword offset_;
  uword size_;
  bool writable_;
};

} // namespace toit
