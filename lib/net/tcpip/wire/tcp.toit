// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by an MIT-style license that can be
// found in the lib/LICENSE file.

import ..checksum show InternetChecksum internet-checksum-sum_ ipv6-checksum
import ..packet show PacketView
import .ipv4 as ipv4
import io show BIG-ENDIAN

MINIMUM-HEADER-SIZE ::= 20
PROTOCOL-NUMBER ::= 6

FLAG-FIN ::= 0x01
FLAG-SYN ::= 0x02
FLAG-RST ::= 0x04
FLAG-PSH ::= 0x08
FLAG-ACK ::= 0x10
FLAG-URG ::= 0x20
FLAG-ECE ::= 0x40
FLAG-CWR ::= 0x80

OPTION-END ::= 0
OPTION-NOP ::= 1
OPTION-MAXIMUM-SEGMENT-SIZE ::= 2
OPTION-SACK-PERMITTED ::= 4
OPTION-SACK ::= 5

/**
A structurally valid TCP segment view.

The fixed header fields are decoded once at parse time; only options and
  the payload are read from the underlying bytes on demand.
*/
class Packet:
  bytes_/PacketView
  header-length/int
  payload-size/int
  source-port/int
  destination-port/int
  sequence-number/int
  acknowledgment-number/int
  flags/int
  window/int
  maximum-segment-size_/int?
  sack-state_/int

  constructor .bytes_ .header-length .maximum-segment-size_
      --sack-state/int=0:
    sack-state_ = sack-state
    data := bytes_.data_
    at := bytes_.from_
    payload-size = bytes_.to_ - at - header-length
    source-port = data[at] << 8 | data[at + 1]
    destination-port = data[at + 2] << 8 | data[at + 3]
    sequence-number = BIG-ENDIAN.uint32 data (at + 4)
    acknowledgment-number = BIG-ENDIAN.uint32 data (at + 8)
    flags = data[at + 13]
    window = data[at + 14] << 8 | data[at + 15]

  checksum -> int: return bytes_.uint16 16
  urgent-pointer -> int: return bytes_.uint16 18
  maximum-segment-size -> int?: return maximum-segment-size_
  sack-permitted -> bool: return (sack-state_ & 1) != 0
  sack-block-count -> int: return (sack-state_ >> 1) & 7

  /**
  Returns one SACK edge, or null when $index is outside the parsed option.

  Edges use a flat representation. Indexes `0, 1` are the left and right
    edges of the first block, indexes `2, 3` are those of the second block,
    and so on through `2 * sack-block-count - 1`.
  */
  sack-edge index/int -> int?:
    if not 0 <= index < 2 * sack-block-count: return null
    return bytes_.uint32 ((sack-state_ >> 4) + 4 * index)

  has-flag flag/int -> bool: return (flags & flag) != 0

  /** Returns data after the complete checked TCP header and options. */
  payload -> PacketView: return bytes_.subview header-length

  /** Copies the payload bytes [$from..$to) into $target at $at. */
  copy-payload-to target/ByteArray --at/int --from/int --to/int -> none:
    if not 0 <= from <= to <= payload-size: throw "OUT_OF_BOUNDS"
    start := bytes_.from_ + header-length
    target.replace at bytes_.data_ (start + from) (start + to)

  /** Returns sequence space consumed by payload plus SYN and FIN. */
  sequence-length -> int:
    result := payload-size
    if (flags & FLAG-SYN) != 0: result++
    if (flags & FLAG-FIN) != 0: result++
    return result

  /** Validates the mandatory TCP checksum using IPv4 or IPv6 addresses. */
  checksum-valid source/ByteArray destination/ByteArray -> bool:
    if source.size != destination.size: return false
    if source.size == 16: return (ipv6-checksum source destination PROTOCOL-NUMBER bytes_) == 0
    if source.size != 4: return false
    return (checksum-for_ source destination bytes_) == 0

  /**
  Validates the checksum using the addresses of the enclosing IPv4 packet
    $ip.
  */
  checksum-valid-in ip/ipv4.Packet -> bool:
    view := ip.bytes_
    return (segment-checksum_ view.data_ (view.from_ + 12) bytes_.data_ bytes_.from_ bytes_.to_) == 0

/** Parses TCP header and option bounds without retaining or copying payload. */
parse bytes/PacketView -> Packet?:
  size := bytes.size
  if size < MINIMUM-HEADER-SIZE: return null
  data := bytes.data_
  base := bytes.from_
  header-length := (data[base + 12] >> 4) * 4
  if header-length < MINIMUM-HEADER-SIZE or header-length > size:
    return null
  if header-length == MINIMUM-HEADER-SIZE: return Packet bytes header-length null
  maximum-segment-size/int? := null
  // Bit zero is SACK-Permitted, bits 1..3 hold the block count, and the
  // remaining bits hold the SACK edge offset. This keeps parsed SACK metadata
  // stable if the retained mutable bytes change without adding per-block state.
  sack-state := 0
  offset := MINIMUM-HEADER-SIZE
  while offset < header-length:
    kind := data[base + offset]
    offset++
    if kind == OPTION-END:
      while offset < header-length:
        if data[base + offset] != 0: return null
        offset++
      break
    if kind == OPTION-NOP: continue
    if offset >= header-length: return null
    length := data[base + offset]
    offset++
    if length < 2 or length - 2 > header-length - offset: return null
    if kind == OPTION-MAXIMUM-SEGMENT-SIZE:
      if length != 4 or maximum-segment-size: return null
      maximum-segment-size = data[base + offset] << 8 | data[base + offset + 1]
      if maximum-segment-size == 0: return null
    else if kind == OPTION-SACK-PERMITTED:
      if length != 2 or (sack-state & 1) != 0: return null
      sack-state |= 1
    else if kind == OPTION-SACK:
      if (sack-state >> 4) != 0 or
          not 10 <= length <= 34 or
          (length - 2) % 8 != 0:
        return null
      sack-state |= offset << 4 | ((length - 2) / 8) << 1
    offset += length - 2
  return Packet bytes header-length maximum-segment-size \
      --sack-state=sack-state

/** Builds one TCP segment with bounded, explicitly represented options. */
build source/ByteArray destination/ByteArray source-port/int destination-port/int
    sequence-number/int acknowledgment-number/int flags/int window/int
    payload/PacketView
    --maximum-segment-size/int?=null
    --sack-permitted/bool=false
    --sack-edges/List?=null
    --urgent-pointer/int=0 -> ByteArray:
  header-size := checked-header-size_ source destination source-port destination-port \
      sequence-number acknowledgment-number flags window payload.size \
      maximum-segment-size sack-permitted sack-edges urgent-pointer
  result := ByteArray (header-size + payload.size)
  payload.copy-to result --at=header-size
  write-header_ result source destination source-port destination-port \
      sequence-number acknowledgment-number flags window payload.size \
      maximum-segment-size sack-permitted sack-edges urgent-pointer header-size 0
  return result

/**
Writes a TCP header and checksum into $bytes at $at.

The $payload-size bytes following the header must already contain the payload.
  $sack-edges is a flat list of alternating left and right 32-bit edges for one
  to four blocks. Payload and bytes outside the segment are preserved. Invalid
  arguments throw `INVALID_ARGUMENT` before any bytes are changed.
*/
write-header bytes/ByteArray source/ByteArray destination/ByteArray
    source-port/int destination-port/int sequence-number/int
    acknowledgment-number/int flags/int window/int
    --payload-size/int --at/int=0 --maximum-segment-size/int?=null
    --sack-permitted/bool=false --sack-edges/List?=null
    --urgent-pointer/int=0 -> none:
  header-size := checked-header-size_ source destination source-port destination-port \
      sequence-number acknowledgment-number flags window payload-size \
      maximum-segment-size sack-permitted sack-edges urgent-pointer
  if not 0 <= at <= bytes.size - header-size - payload-size:
    throw "INVALID_ARGUMENT"
  write-header_ bytes source destination source-port destination-port \
      sequence-number acknowledgment-number flags window payload-size \
      maximum-segment-size sack-permitted sack-edges urgent-pointer header-size at

checked-header-size_ source/ByteArray destination/ByteArray
    source-port/int destination-port/int sequence-number/int
    acknowledgment-number/int flags/int window/int payload-size/int
    maximum-segment-size/int? sack-permitted/bool sack-edges/List?
    urgent-pointer/int -> int:
  if source.size != destination.size or (source.size != 4 and source.size != 16) or
      not 0 < source-port <= 0xffff or
      not 0 < destination-port <= 0xffff or
      not 0 <= sequence-number <= 0xffff_ffff or
      not 0 <= acknowledgment-number <= 0xffff_ffff or
      not 0 <= flags <= 0xff or not 0 <= window <= 0xffff or
      not 0 <= urgent-pointer <= 0xffff or
      (maximum-segment-size and
        (not 0 < maximum-segment-size <= 0xffff)) or
      payload-size < 0:
    throw "INVALID_ARGUMENT: ports=$source-port/$destination-port seq=$sequence-number ack=$acknowledgment-number flags=$flags window=$window payload=$payload-size mss=$maximum-segment-size urgent=$urgent-pointer"
  options-size := (maximum-segment-size ? 4 : 0) + (sack-permitted ? 2 : 0)
  if sack-edges:
    if not 2 <= sack-edges.size <= 8 or sack-edges.size % 2 != 0:
      throw "INVALID_ARGUMENT"
    sack-edges.size.repeat: | index/int |
      edge := sack-edges[index]
      if edge is not int or not 0 <= edge <= 0xffff_ffff:
        throw "INVALID_ARGUMENT"
    options-size += 2 + 4 * sack-edges.size
  padded-options-size := ((options-size + 3) / 4) * 4
  header-size := MINIMUM-HEADER-SIZE + padded-options-size
  if header-size > 60 or payload-size > 0xffff - header-size:
    throw "INVALID_ARGUMENT"
  return header-size

write-header_ result/ByteArray source/ByteArray destination/ByteArray
    source-port/int destination-port/int sequence-number/int
    acknowledgment-number/int flags/int window/int payload-size/int
    maximum-segment-size/int? sack-permitted/bool sack-edges/List?
    urgent-pointer/int header-size/int at/int -> none:
  segment-size := header-size + payload-size
  BIG-ENDIAN.put-uint16 result at source-port
  BIG-ENDIAN.put-uint16 result (at + 2) destination-port
  BIG-ENDIAN.put-uint32 result (at + 4) sequence-number
  BIG-ENDIAN.put-uint32 result (at + 8) acknowledgment-number
  result[at + 12] = (header-size / 4) << 4
  result[at + 13] = flags
  BIG-ENDIAN.put-uint16 result (at + 14) window
  BIG-ENDIAN.put-uint16 result (at + 16) 0
  BIG-ENDIAN.put-uint16 result (at + 18) urgent-pointer
  option-offset := at + MINIMUM-HEADER-SIZE
  (header-size - MINIMUM-HEADER-SIZE).repeat: | index/int |
    result[option-offset + index] = 0
  if maximum-segment-size:
    result[option-offset] = OPTION-MAXIMUM-SEGMENT-SIZE
    result[option-offset + 1] = 4
    BIG-ENDIAN.put-uint16 result (option-offset + 2) maximum-segment-size
    option-offset += 4
  if sack-permitted:
    result[option-offset] = OPTION-SACK-PERMITTED
    result[option-offset + 1] = 2
    option-offset += 2
  if sack-edges:
    result[option-offset] = OPTION-SACK
    result[option-offset + 1] = 2 + 4 * sack-edges.size
    option-offset += 2
    sack-edges.size.repeat: | index/int |
      BIG-ENDIAN.put-uint32 result (option-offset + 4 * index) sack-edges[index]
  checksum/int := ?
  if source.size == 4:
    sum := internet-checksum-sum_ source 0 4 0
    sum = internet-checksum-sum_ destination 0 4 sum
    sum = fold_ (sum + PROTOCOL-NUMBER + segment-size)
    checksum = 0xffff - (internet-checksum-sum_ result at (at + segment-size) sum)
  else:
    checksum = ipv6-checksum source destination PROTOCOL-NUMBER
        PacketView result --from=at --to=(at + segment-size)
  BIG-ENDIAN.put-uint16 result (at + 16) checksum

/**
Returns the one's complement checksum of a segment $data[$from..$to] under
  the IPv4 pseudo header whose source and destination addresses are the eight
  bytes at $addresses[$address-offset..].
*/
segment-checksum_ addresses/ByteArray address-offset/int data/ByteArray from/int to/int -> int:
  sum := internet-checksum-sum_ addresses address-offset (address-offset + 8) 0
  sum = fold_ (sum + PROTOCOL-NUMBER + (to - from))
  return 0xffff - (internet-checksum-sum_ data from to sum)

fold_ sum/int -> int:
  while sum > 0xffff: sum = (sum & 0xffff) + (sum >> 16)
  return sum

checksum-for_ source/ByteArray destination/ByteArray segment/PacketView -> int:
  checksum := pseudo-header-checksum_ source destination segment.size
  checksum.add segment
  return checksum.value

pseudo-header-checksum_ source/ByteArray destination/ByteArray size/int \
    -> InternetChecksum:
  checksum := InternetChecksum
  checksum.add (PacketView source)
  checksum.add (PacketView destination)
  checksum.add-byte 0
  checksum.add-byte PROTOCOL-NUMBER
  checksum.add-uint16 size
  return checksum
