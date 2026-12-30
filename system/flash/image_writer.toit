// Copyright (C) 2022 Toitware ApS.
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

import crypto.sha256 show Sha256
import io show LITTLE-ENDIAN
import uuid
import system
import system.services show ServiceProvider ServiceResource
import system.api.containers show ContainerService

import .allocation
import .registry
import .reservation
import ..out-of-memory

IMAGE-WORD-SIZE  ::= system.BYTES-PER-WORD
IMAGE-CHUNK-SIZE ::= (system.BITS-PER-WORD + 1) * IMAGE-WORD-SIZE

COMMIT-OUT-OF-MEMORY-RETRIES_ ::= 3

// Where the image id is in the bytes an image writer is given (the
// relocatable format): after the relocation bits of the first chunk (one
// word) and the header's marker and checksum.
IMAGE-ID-FROM_ ::= IMAGE-WORD-SIZE + FLASH-ALLOCATION-HEADER-ID-OFFSET
IMAGE-ID-TO_   ::= IMAGE-ID-FROM_ + FLASH-ALLOCATION-HEADER-ID-SIZE

/**
The header flag (first metadata byte) of an image whose id the system
  checked to be its content id when it was committed: set only here, at
  the commit of an image flagged untrusted, and cleared from the flags of
  every other commit. Images installed trusted, and images installed by a
  firmware without this check, don't have it: their id is what their
  installer or their author wrote (see `ContainerIdentity` in the
  system.containers library). Bit 3: bits 0 to 2 are the installer's
  flags (lib/system/api/containers.toit), bits 4 to 7 the VM's
  (src/flash_allocation.h; bit 4 is taken by the verdict log of another
  change).
*/
FLASH-PROGRAM-CONTENT-ID-MASK ::= 1 << 3
COMMIT-OUT-OF-MEMORY-DELAY-MS_ ::= 250

class ContainerImageWriter extends ServiceResource:
  reservation_/FlashReservation? := ?
  // The size of the reservation: the pages after the committed allocation
  // (an image's shipped certificate block, unless the VM keeps it as part of
  // the allocation) are erased by the commit and go back to the registry
  // (FlashRegistry.release-tail).
  reserved-size/int
  image_/ByteArray ::= ?

  // We buffer the partial last chunk, because we have to write
  // the image in full chunks.
  partial-chunk_/ByteArray? := ByteArray IMAGE-CHUNK-SIZE
  partial-chunk-fill_/int := 0

  // The content id of the bytes written so far (see $content-id):
  // the digest of every byte with the id's bytes zeroed, the id's bytes and
  // the relocation bits of the first chunk, which tell which header words
  // are relocated.
  digest_/Sha256? := Sha256
  content-id_/uuid.Uuid? := null
  content-digest_/ByteArray? := null
  written_/int := 0
  stream-id_/ByteArray ::= ByteArray FLASH-ALLOCATION-HEADER-ID-SIZE
  first-relocation-bits_/ByteArray ::= ByteArray IMAGE-WORD-SIZE

  constructor provider/ServiceProvider client/int .reservation_:
    reserved-size = reservation_.size
    image_ = image-writer-create_ reservation_.offset reservation_.size
    super provider client

  write data/ByteArray -> none:
    record-content_ data
    List.chunk-up 0 data.size (IMAGE-CHUNK-SIZE - partial-chunk-fill_) IMAGE-CHUNK-SIZE: | from to size |
      if size == IMAGE-CHUNK-SIZE:
        assert: partial-chunk-fill_ == 0
        image-writer-write_ image_ data from to
      else:
        partial-chunk_.replace partial-chunk-fill_ data from to
        partial-chunk-fill_ += size
        if partial-chunk-fill_ == IMAGE-CHUNK-SIZE:
          image-writer-write_ image_ partial-chunk_ 0 IMAGE-CHUNK-SIZE
          partial-chunk-fill_ = 0

  commit --flags/int --data/int -> FlashAllocation:
    try:
      if partial-chunk-fill_ > 0: throw "Incomplete image"
      flags &= ~FLASH-PROGRAM-CONTENT-ID-MASK
      if flags & ContainerService.FLAG-UNTRUSTED != 0:
        if not content-id: throw "INVALID_IMAGE_ID"
        flags |= FLASH-PROGRAM-CONTENT-ID-MASK
      metadata := #[flags, 0, 0, 0, 0]
      LITTLE-ENDIAN.put-uint32 metadata 1 data
      // The install-time verification of an untrusted image may run out
      // of memory (OUT_OF_MEMORY: no verdict, nothing written yet) while
      // other containers' heaps are large; they shrink again at their
      // next collection, so the commit is tried again a few times.
      // The same for the system process out of memory in the primitive
      // (ALLOCATION_FAILED: the verdict's error message; nothing written).
      // Then sandboxed containers lose before the install fails, as for
      // opening the writer: they are stopped one at a time, the one
      // reserving the most memory first, each followed by another attempt
      // ($out-of-memory-relief_). Only trusted code installs images.
      attempt := 0
      while true:
        exception := catch --unwind=(: not is-out-of-memory-error_ it):
          image-writer-commit_ image_ metadata
        if not exception: break
        if attempt >= COMMIT-OUT-OF-MEMORY-RETRIES_:
          relief := out-of-memory-relief_
          if not relief or not relief.call: throw "OUT_OF_MEMORY"
          // The stopped container's memory is freed when its processes end.
          sleep --ms=OUT-OF-MEMORY-RETRY-DELAY-MS_
          continue
        attempt++
        sleep --ms=COMMIT-OUT-OF-MEMORY-DELAY-MS_ * attempt
      return FlashAllocation.committed reservation_.offset
    finally:
      close

  record-content_ data/ByteArray -> none:
    if not digest_:
      // Written after $content-id was asked for: no content id.
      content-id_ = null
      content-digest_ = null
      return
    from := written_
    to := from + data.size
    written_ = to
    if from < IMAGE-WORD-SIZE:
      end := min to IMAGE-WORD-SIZE
      first-relocation-bits_.replace from data 0 (end - from)
    if to <= IMAGE-ID-FROM_ or from >= IMAGE-ID-TO_:
      digest_.add data
      return
    id-from := max from IMAGE-ID-FROM_
    id-to := min to IMAGE-ID-TO_
    digest_.add data 0 (id-from - from)
    digest_.add (ByteArray id-to - id-from)
    digest_.add data (id-to - from) data.size
    stream-id_.replace (id-from - IMAGE-ID-FROM_) data (id-from - from) (id-to - from)

  /**
  The image's id if it is its content id, null otherwise; call it when
    every byte is written. The content id is the first 16 bytes of the
    SHA-256 of every byte written, with the 16 bytes of the id zeroed (the
    tool that builds images computes the same, see `content-id` in
    tools/snapshot_to_image.toit). No word of the header may be
    relocated: the id in the header is then the id that was digested, and
    the program's size, which the VM reads from the header after
    relocation, doesn't depend on the address the image is installed at.

  An untrusted image's author can't choose its id this way: the services
    that key stored data and grants by image id (see `ContainerIdentity` in
    the system.containers library) bind them to the image's program,
    assets and certificate.
  */
  content-id -> uuid.Uuid?:
    if content-id_ or not digest_: return content-id_
    content-digest_ = digest_.get
    expected := content-digest_[..FLASH-ALLOCATION-HEADER-ID-SIZE]
    digest_ = null
    bits := IMAGE-WORD-SIZE == 4
        ? LITTLE-ENDIAN.uint32 first-relocation-bits_ 0
        : LITTLE-ENDIAN.int64 first-relocation-bits_ 0
    header-words := (FLASH-ALLOCATION-HEADER-SIZE + IMAGE-WORD-SIZE - 1) / IMAGE-WORD-SIZE
    if bits & ((1 << header-words) - 1) != 0: return null
    if written_ < IMAGE-ID-TO_ or expected != stream-id_: return null
    content-id_ = uuid.Uuid expected
    return content-id_

  /**
  The whole SHA-256 (32 bytes) whose first 16 bytes are the content id
    (see $content-id): of every byte written, with the id's 16 bytes
    zeroed. Call it when every byte is written; null if bytes were written
    after it (or $content-id) was asked for.

  A trusted installer compares it with the digest computed the same way
    over the image file that was reviewed, before it commits the image: the
    image id has 128 bits, so an author could look for two images with one
    id (a collision, about 2^64 SHA-256 computations), but not for two with
    one digest.
  */
  content-digest -> ByteArray?:
    content-id
    return content-digest_

  on-closed -> none:
    digest_ = null
    reservation_.close
    reservation_ = null
    partial-chunk_ = null
    image-writer-close_ image_

// ----------------------------------------------------------------------------

image-writer-create_ offset size:
  #primitive.image.writer-create

image-writer-write_ image part/ByteArray from/int to/int:
  #primitive.image.writer-write

image-writer-commit_ image metadata/ByteArray:
  #primitive.image.writer-commit

image-writer-close_ image:
  #primitive.image.writer-close
