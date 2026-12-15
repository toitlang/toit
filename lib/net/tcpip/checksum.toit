// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by an MIT-style license that can be
// found in the lib/LICENSE file.

import .packet show PacketView

/** Implements the streaming Internet checksum from RFC 1071. */
class InternetChecksum:
  sum_/int := 0
  pending-high-byte_/int? := null

  /** Adds all bytes in $view to this checksum. */
  add view/PacketView -> none:
    data := view.data_
    offset := view.from_
    end := view.to_
    if pending-high-byte_ and offset < end:
      add-byte data[offset++]
    if offset >= end: return
    even-end := end - ((end - offset) & 1)
    if even-end > offset: sum_ = internet-checksum-sum_ data offset even-end sum_
    if even-end < end: pending-high-byte_ = data[end - 1]

  /** Adds one byte to the checksum stream. */
  add-byte byte/int -> none:
    if not 0 <= byte <= 0xff: throw "INVALID_ARGUMENT"
    if pending-high-byte_:
      add-word_ pending-high-byte_ << 8 | byte
      pending-high-byte_ = null
    else:
      pending-high-byte_ = byte

  /** Adds one big-endian 16-bit word to the checksum stream. */
  add-uint16 value/int -> none:
    if not 0 <= value <= 0xffff: throw "INVALID_ARGUMENT"
    if pending-high-byte_:
      add-byte value >> 8
      add-byte value & 0xff
    else:
      add-word_ value

  /** Returns the one's complement checksum without changing this object. */
  value -> int:
    sum := sum_
    if pending-high-byte_: sum += pending-high-byte_ << 8
    return (~(fold_ sum)) & 0xffff

  add-word_ word/int -> none:
    sum_ = fold_ (sum_ + word)

  static fold_ sum/int -> int:
    while sum > 0xffff: sum = (sum & 0xffff) + (sum >> 16)
    return sum

/** Computes the Internet checksum of $view. */
internet-checksum view/PacketView -> int:
  return 0xffff - (internet-checksum-sum_ view.data_ view.from_ view.to_ 0)

/**
Computes the Internet checksum of $payload with its IPv6 pseudo-header.

The $source and $destination are 16-byte IPv6 addresses. The $protocol is
  the upper-layer protocol number, and $payload contains only the upper-layer
  message.
*/
ipv6-checksum source/ByteArray destination/ByteArray protocol/int payload/PacketView -> int:
  length := payload.size
  if source.size != 16 or destination.size != 16 or
      not 0 <= protocol <= 0xff or length > 0xffff_ffff:
    throw "INVALID_ARGUMENT"
  sum := internet-checksum-sum_ source 0 16 0
  sum = internet-checksum-sum_ destination 0 16 sum
  sum = InternetChecksum.fold_ (sum + (length >> 16) + (length & 0xffff) + protocol)
  // Keep the primitive's 32-bit accumulator from overflowing on jumbograms.
  offset := payload.from_
  while payload.to_ - offset > 0x1_0000:
    end := offset + 0x1_0000
    sum = internet-checksum-sum_ payload.data_ offset end sum
    offset = end
  return 0xffff - (internet-checksum-sum_ payload.data_ offset payload.to_ sum)

/** Adds $data[$from..$to] to the folded one's complement sum $initial. */
internet-checksum-sum_ data/ByteArray from/int to/int initial/int -> int:
  #primitive.core.internet-checksum
