// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by an MIT-style license that can be
// found in the lib/LICENSE file.

import io show BIG-ENDIAN

import ..packet show PacketView

MINIMUM-HEADER-SIZE ::= 40
MAXIMUM-PAYLOAD-SIZE ::= 0xffff

PROTOCOL-HOP-BY-HOP ::= 0
PROTOCOL-TCP ::= 6
PROTOCOL-UDP ::= 17
PROTOCOL-ROUTING ::= 43
PROTOCOL-FRAGMENT ::= 44
PROTOCOL-ESP ::= 50
PROTOCOL-AH ::= 51
PROTOCOL-ICMP6 ::= 58
PROTOCOL-NO-NEXT-HEADER ::= 59
PROTOCOL-DESTINATION-OPTIONS ::= 60

FRAGMENT-HEADER-SIZE_ ::= 8

/** A structurally valid IPv6 packet view. */
class Packet:
  bytes_/PacketView
  /** The offset of the transport payload or fragment data. */
  header-length/int
  /** The complete IPv6 packet size, excluding link-layer padding. */
  total-length/int
  /** The final Next Header value, or the Fragment header's value for reassembly. */
  protocol/int
  /** The offset of the fragment data in the original packet, in bytes. */
  fragment-offset/int
  more-fragments/bool
  /** The Fragment header's identification, if present. */
  identification/int?
  /** The offset of the Next Header field that refers to the Fragment header. */
  fragment-link-offset/int?

  constructor .bytes_ .header-length .total-length .protocol
      --.fragment-offset=0 --.more-fragments=false --.identification=null
      --.fragment-link-offset=null:

  hop-limit -> int: return bytes_.byte-at 7

  /** Returns a copy of the source address. */
  source -> ByteArray: return (bytes_.subview 8 --to=24).copy

  /** Returns a copy of the destination address. */
  destination -> ByteArray: return (bytes_.subview 24 --to=40).copy

  source-equals address/ByteArray -> bool: return address-equals_ 8 address
  destination-equals address/ByteArray -> bool: return address-equals_ 24 address

  /** Returns whether the packet needs reassembly. */
  fragmented -> bool: return fragment-offset != 0 or more-fragments

  /** Returns the packet headers preceding $payload. */
  header -> PacketView: return bytes_.subview 0 --to=header-length

  /** Returns the transport payload or the data to be reassembled. */
  payload -> PacketView:
    end := not fragmented and protocol == PROTOCOL-NO-NEXT-HEADER ? header-length : total-length
    return bytes_.subview header-length --to=end

  address-equals_ offset/int address/ByteArray -> bool:
    if address.size != 16: return false
    at := bytes_.from_ + offset
    16.repeat: | index |
      if bytes_.data_[at + index] != address[index]: return false
    return true

/**
Parses the IPv6 base header and supported extension headers.

Returns null for malformed packets, jumbograms, AH, ESP, active Routing
  headers, and options requiring discard. Noninitial fragment data is opaque.
  Upper-layer header validation and fragment reassembly belong to the caller.
*/
parse bytes/PacketView -> Packet?:
  if bytes.size < MINIMUM-HEADER-SIZE or (bytes.byte-at 0) >> 4 != 6: return null
  total-length := MINIMUM-HEADER-SIZE + (bytes.uint16 4)
  if total-length > bytes.size: return null

  at := MINIMUM-HEADER-SIZE
  protocol := bytes.byte-at 6
  next-header-offset := 6
  fragment-offset := 0
  fragment-data-start := 0
  fragment-protocol := 0
  fragment-link-offset/int? := null
  more-fragments := false
  identification/int? := null

  while true:
    if protocol == PROTOCOL-FRAGMENT:
      if identification != null or at + FRAGMENT-HEADER-SIZE_ > total-length: return null
      field := bytes.uint16 (at + 2)
      fragment-offset = field & 0xfff8
      more-fragments = (field & 1) != 0
      identification = bytes.uint32 (at + 4)
      fragment-link-offset = next-header-offset
      fragment-data-start = at + FRAGMENT-HEADER-SIZE_
      fragment-protocol = bytes.byte-at at
      fragment-size := total-length - fragment-data-start
      if more-fragments and (fragment-size == 0 or (fragment-size & 7) != 0): return null
      if fragment-offset != 0 and fragment-size == 0: return null
      reassembled-size := at - MINIMUM-HEADER-SIZE + fragment-offset + fragment-size
      if reassembled-size > MAXIMUM-PAYLOAD-SIZE: return null
      at = fragment-data-start
      protocol = fragment-protocol
      if fragment-offset != 0: break
    else if protocol == PROTOCOL-HOP-BY-HOP or protocol == PROTOCOL-DESTINATION-OPTIONS or
        protocol == PROTOCOL-ROUTING:
      if protocol == PROTOCOL-HOP-BY-HOP and at != MINIMUM-HEADER-SIZE: return null
      if at + 2 > total-length: return null
      end := at + 8 * (1 + (bytes.byte-at (at + 1)))
      if end > total-length: return null
      if protocol == PROTOCOL-ROUTING:
        if (bytes.byte-at (at + 3)) != 0: return null
      else if not (options-valid_ bytes (at + 2) end): return null
      protocol = bytes.byte-at at
      next-header-offset = at
      at = end
    else:
      if protocol == PROTOCOL-AH or protocol == PROTOCOL-ESP: return null
      break

  if fragment-offset == 0 and more-fragments and protocol == PROTOCOL-TCP:
    // The first fragment must contain the complete TCP header, including options.
    if total-length - at < 20: return null
    tcp-header-size := ((bytes.byte-at (at + 12)) >> 4) * 4
    if not 20 <= tcp-header-size <= total-length - at: return null

  // Keep the entire Fragmentable Part available for reassembly.
  if fragment-offset != 0 or more-fragments:
    at = fragment-data-start
    protocol = fragment-protocol
  return Packet bytes at total-length protocol --identification=identification
      --fragment-offset=fragment-offset
      --fragment-link-offset=fragment-link-offset
      --more-fragments=more-fragments

options-valid_ bytes/PacketView at/int end/int -> bool:
  while at < end:
    type := bytes.byte-at at++
    if type == 0: continue  // Pad1 is a single byte.
    if at == end or (type & 0xc0) != 0: return false
    length := bytes.byte-at at++
    at += length
    if at > end: return false
  return true

/** Builds an IPv6 packet with $headroom unused bytes before its base header. */
build source/ByteArray destination/ByteArray protocol/int payload/PacketView
    --hop-limit/int=64 --headroom/int=0 -> ByteArray:
  packet-size := MINIMUM-HEADER-SIZE + payload.size
  if not 0 <= headroom <= int.MAX - packet-size or payload.size > MAXIMUM-PAYLOAD-SIZE:
    throw "INVALID_ARGUMENT"
  result := ByteArray (headroom + packet-size)
  write-header result source destination protocol --at=headroom
      --payload-size=payload.size
      --hop-limit=hop-limit
  payload.copy-to result --at=(headroom + MINIMUM-HEADER-SIZE)
  return result

/** Writes a base IPv6 header at $at, leaving $payload-size payload bytes untouched. */
write-header buffer/ByteArray source/ByteArray destination/ByteArray protocol/int
    --at/int=0 --payload-size/int --hop-limit/int=64 -> none:
  if source.size != 16 or destination.size != 16 or
      not 0 <= protocol <= 0xff or not 0 <= hop-limit <= 0xff or
      not 0 <= payload-size <= MAXIMUM-PAYLOAD-SIZE or
      not 0 <= at <= buffer.size - MINIMUM-HEADER-SIZE - payload-size:
    throw "INVALID_ARGUMENT"
  BIG-ENDIAN.put-uint32 buffer at 0x6000_0000
  BIG-ENDIAN.put-uint16 buffer (at + 4) payload-size
  buffer[at + 6] = protocol
  buffer[at + 7] = hop-limit
  buffer.replace (at + 8) source
  buffer.replace (at + 24) destination
