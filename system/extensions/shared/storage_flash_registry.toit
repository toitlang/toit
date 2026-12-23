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

import io show LITTLE-ENDIAN
import system.assets
import uuid show *

import ...flash.allocation show
    FlashAllocation
    FLASH-ALLOCATION-HEADER-METADATA-SIZE
    FLASH-ALLOCATION-HEADER-SIZE
    FLASH-ALLOCATION-TYPE-REGION

import ...flash.registry show FlashRegistry FLASH-REGISTRY-PAGE-SIZE
import ...storage show StorageServiceProvider
import ...storage.bucket show BucketResource

class FlashRegistryBucketResource extends BucketResource:
  root/string
  bucket/FlashBucket? := ?

  constructor provider/StorageServiceProvider client/int .root:
    bucket = FlashBucket root --registry=provider.registry
    super provider client

  get key/string -> ByteArray?:
    return bucket.get key

  set key/string value/ByteArray -> none:
    bucket.set key value

  remove key/string -> none:
    bucket.remove key

  on-closed -> none:
    bucket.unuse root
    bucket = null

/**
The $FlashBucket represents a single bucket in flash. It is shared
  by all resources for the same bucket, so the caching works.
*/
class FlashBucket:
  static NAMESPACE ::= "flash:bucket"

  id/Uuid
  registry/FlashRegistry

  cache-allocation_/FlashAllocation? := null
  cache-entries_/Map? := null
  cache-sequence_/int := 0
  users_/int := 0

  static instances_ := {:}  // Map<string, FlashBucket>

  constructor.internal_ --.id --.registry:
    allocation := find-allocation_ --id=id --registry=registry
    if allocation:
      cache-allocation_ = allocation
      cache-sequence_ = decode-sequence_ allocation.metadata
      pages := flash-get-all-pages_ allocation.offset
      entries/Map? := null
      // If the contents are damaged, then the bucket is treated as empty. Otherwise
      // it could never be used again. The next update replaces the allocation.
      catch --trace --unwind=(: not is-damage_ it):
        entries = assets.decode pages[FLASH-ALLOCATION-HEADER-SIZE..]
      if entries:
        // The found entry values point into flash. Copy them to RAM before the
        // currently cached allocation can be freed.
        cache-entries_ = entries.map: | key value | value.copy

  /**
  Whether the $error of decoding a bucket is caused by its contents.

  Other errors, like a lack of memory, must not make a bucket look empty: the
    next update would then drop its entries.
  */
  static is-damage_ error/any -> bool:
    return error == "OUT_OF_BOUNDS"
        or error == "ILLEGAL_UTF_8"
        or error is string and error.starts-with "cannot decode assets"

  constructor root/string --registry/FlashRegistry:
    instance := instances_.get root --init=:
      id := Uuid.uuid5 NAMESPACE root
      FlashBucket.internal_ --id=id --registry=registry
    return instance.use

  use -> FlashBucket:
    users_++
    return this

  unuse root/string -> none:
    if users_-- > 1: return
    instances_.remove root

  get key/string -> ByteArray?:
    entries := cache-entries_
    return entries and entries.get key --if-present=:
      // Avoid neutering the cached entry when it is sent to a client.
      ByteArraySlice_ it 0 it.size

  set key/string value/ByteArray -> none:
    update_ --extend: it[key] = value

  remove key/string -> none:
    update_ --no-extend: it.remove key --if-absent=: return

  update_ --extend/bool [block] -> none:
    entries := cache-entries_
    if not entries:
      if not extend: return
      entries = {:}
      cache-entries_ = entries
    block.call entries
    existing := cache-allocation_
    if entries.is-empty:
      cache-entries_ = null
      cache-allocation_ = null
    else:
      encoded := assets.encode entries
      size := FLASH-ALLOCATION-HEADER-SIZE + encoded.size
      reservation := registry.reserve size
      if not reservation: throw "OUT_OF_SPACE"
      sequence := cache-sequence_ + 1
      cutoff := FLASH-REGISTRY-PAGE-SIZE - FLASH-ALLOCATION-HEADER-SIZE
      if encoded.size > cutoff:
        flash-write-non-header-pages_ reservation.offset encoded[cutoff..]
      else:
        cutoff = encoded.size
      cache-allocation_ = registry.allocate reservation
          --type=FLASH-ALLOCATION-TYPE-REGION
          --id=id
          --metadata=(encode-sequence_ sequence)
          --content=encoded[..cutoff]
      cache-sequence_ = sequence
    if existing: registry.free existing

  /**
  Finds the newest allocation for the bucket with the given $id.

  An update writes the new allocation before it frees the old one. If the power
    is lost in between, then both are in the flash. The older ones are
    freed here, as they would otherwise come back once the newest one is replaced.
  */
  static find-allocation_ --id/Uuid --registry/FlashRegistry -> FlashAllocation?:
    newest/FlashAllocation? := null
    stale := []
    registry.do: | allocation/FlashAllocation |
      if allocation.type != FLASH-ALLOCATION-TYPE-REGION: continue.do
      // Buckets and regions use separate UUID namespaces.
      if allocation.id != id: continue.do
      if not newest:
        newest = allocation
      else if (decode-sequence_ allocation.metadata) > (decode-sequence_ newest.metadata):
        stale.add newest
        newest = allocation
      else:
        stale.add allocation
    stale.do: registry.free it
    return newest

  static encode-sequence_ sequence/int -> ByteArray:
    metadata := ByteArray FLASH-ALLOCATION-HEADER-METADATA-SIZE
    LITTLE-ENDIAN.put-uint metadata metadata.size 0 sequence
    return metadata

  static decode-sequence_ metadata/ByteArray -> int:
    // Allocations from before the introduction of sequence numbers have all bits set.
    if (metadata.every: it == 0xff): return 0
    return LITTLE-ENDIAN.read-uint metadata metadata.size 0

// --------------------------------------------------------------------------

flash-get-all-pages_ offset/int -> ByteArray:
  #primitive.flash.get-all-pages

flash-write-non-header-pages_ offset/int content/ByteArray -> none:
  #primitive.flash.write-non-header-pages
