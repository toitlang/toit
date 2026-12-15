// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by an MIT-style license that can be
// found in the lib/LICENSE file.

import ..checksum show internet-checksum internet-checksum-sum_
import ..packet show PacketView
import io show BIG-ENDIAN

MINIMUM-HEADER-SIZE ::= 20
PROTOCOL-ICMP ::= 1
PROTOCOL-IGMP ::= 2
PROTOCOL-UDP ::= 17

/** A structurally valid IPv4 packet view. */
class Packet:
  bytes_/PacketView
  header-length/int
  total-length/int
  /** The transport protocol number. */
  protocol/int
  /** The TTL. */
  ttl/int
  /** The flags and fragment-offset field. */
  fragmentation/int

  constructor .bytes_ .header-length .total-length:
    data := bytes_.data_
    at := bytes_.from_
    protocol = data[at + 9]
    ttl = data[at + 8]
    fragmentation = data[at + 6] << 8 | data[at + 7]

  /** Returns true when the IPv4 header checksum is valid. */
  checksum-valid -> bool:
    at := bytes_.from_
    return (internet-checksum-sum_ bytes_.data_ at (at + header-length) 0) == 0xffff

  /** Returns whether the source address equals $address. */
  source-equals address/ByteArray -> bool: return address-equals_ 12 address

  /** Returns whether the destination address equals $address. */
  destination-equals address/ByteArray -> bool: return address-equals_ 16 address

  // Package-private hot-path access without materializing the address.
  source-octet_ index/int -> int:
    if not 0 <= index < 4: throw "OUT_OF_BOUNDS"
    return bytes_.byte-at (12 + index)

  /** Returns a copy of the source address. */
  source -> ByteArray: return (bytes_.subview 12 --to=16).copy

  /** The source address as a 32-bit key, without allocating. */
  source-key -> int: return bytes_.uint32 12

  /** The destination address as a 32-bit key, without allocating. */
  destination-key -> int: return bytes_.uint32 16

  /** The raw header bytes, for transport checksums over the pseudo header. */
  header -> PacketView: return bytes_.subview 0 --to=header-length

  /** Returns a copy of the destination address. */
  destination -> ByteArray: return (bytes_.subview 16 --to=20).copy

  /** Returns the IPv4 payload without trailing Ethernet padding. */
  payload -> PacketView:
    return bytes_.subview header-length --to=total-length

  /** Returns the bounded options and padding from the received header. */
  options -> PacketView: return bytes_.subview MINIMUM-HEADER-SIZE --to=header-length

  /**
  Validates option lengths and applies the current receive option policy.

  Returns null on success. NOP/EOL and well-formed unimplemented options are
    ignored by the IP layer. Source routing is explicitly rejected rather
    than interpreted as ordinary destination routing. Bytes after EOL must
    be zero padding. The scan is bounded by the 40-byte IPv4 options limit.
  */
  options-error -> string?:
    at := MINIMUM-HEADER-SIZE
    while at < header-length:
      type := bytes_.byte-at at
      if type == 0:
        while at < header-length:
          if (bytes_.byte-at at) != 0: return "invalid-ipv4-options"
          at++
        return null
      if type == 1:
        at++
        continue
      if at + 2 > header-length: return "invalid-ipv4-options"
      length := bytes_.byte-at (at + 1)
      if length < 2 or at + length > header-length: return "invalid-ipv4-options"
      if type == 131 or type == 137: return "ipv4-source-route-disabled"
      at += length
    return null

  /** Returns the bounded portion quoted by an ICMP error. */
  quote-for-error -> PacketView:
    quote-size := min total-length (header-length + 8)
    return bytes_.subview 0 --to=quote-size

  address-equals_ offset/int address/ByteArray -> bool:
    if address.size != 4: return false
    data := bytes_.data_
    at := bytes_.from_ + offset
    return data[at] == address[0] and data[at + 1] == address[1] and
        data[at + 2] == address[2] and data[at + 3] == address[3]

/** The captured IPv4 prefix carried in an ICMP error. */
class QuotedPacket:
  bytes_/PacketView
  header-length/int

  constructor .bytes_ .header-length:

  /** Returns the quoted transport protocol number. */
  protocol -> int: return bytes_.byte-at 9

  /** Returns the quoted flags and fragment-offset field. */
  fragmentation -> int: return bytes_.uint16 6

  /** Returns the quoted IPv4 identification. */
  identification -> int: return bytes_.uint16 4

  /** Returns the original datagram length recorded by the quoted header. */
  total-length -> int: return bytes_.uint16 2

  /** Returns whether the quoted source equals $address. */
  source-equals address/ByteArray -> bool: return address-equals_ 12 address

  /** Returns whether the quoted destination equals $address. */
  destination-equals address/ByteArray -> bool: return address-equals_ 16 address

  // Package-private access avoids copying or a block invocation during the
  // allocation-sensitive compact transport association commit.
  source-octet_ index/int -> int:
    if not 0 <= index < 4: throw "OUT_OF_BOUNDS"
    return bytes_.byte-at (12 + index)

  destination-octet_ index/int -> int:
    if not 0 <= index < 4: throw "OUT_OF_BOUNDS"
    return bytes_.byte-at (16 + index)

  /** Returns a copy of the quoted destination address. */
  destination -> ByteArray: return (bytes_.subview 16 --to=20).copy

  /** Returns the captured transport prefix after the IPv4 header. */
  payload-prefix -> PacketView: return bytes_.subview header-length

  /** Returns whether the complete quoted header checksum is valid. */
  checksum-valid -> bool:
    return (internet-checksum (bytes_.subview 0 --to=header-length)) == 0

  address-equals_ offset/int address/ByteArray -> bool:
    if address.size != 4: return false
    data := bytes_.data_
    at := bytes_.from_ + offset
    return data[at] == address[0] and data[at + 1] == address[1] and
        data[at + 2] == address[2] and data[at + 3] == address[3]

/** Parses IPv4 structural lengths, returning null when they are invalid. */
parse bytes/PacketView -> Packet?:
  size := bytes.size
  if size < MINIMUM-HEADER-SIZE: return null
  data := bytes.data_
  at := bytes.from_
  version-and-ihl := data[at]
  if version-and-ihl >> 4 != 4: return null
  header-length := (version-and-ihl & 0x0f) * 4
  if header-length < MINIMUM-HEADER-SIZE or header-length > size:
    return null
  total-length := data[at + 2] << 8 | data[at + 3]
  if total-length < header-length or total-length > size: return null
  return Packet bytes header-length total-length

/** Parses an IPv4 header captured in an ICMP error quote. */
parse-quote bytes/PacketView -> QuotedPacket?:
  if bytes.size < MINIMUM-HEADER-SIZE: return null
  version-and-ihl := bytes.byte-at 0
  if version-and-ihl >> 4 != 4: return null
  header-length := (version-and-ihl & 0x0f) * 4
  if header-length < MINIMUM-HEADER-SIZE or header-length > bytes.size:
    return null
  original-length := bytes.uint16 2
  if original-length < header-length or bytes.size > original-length: return null
  return QuotedPacket bytes header-length

/** Builds an IPv4 packet with a 20-byte header. */
build source/ByteArray destination/ByteArray protocol/int payload/PacketView
    --identification/int
    --ttl/int=64
    --dont-fragment/bool=false -> ByteArray:
  return build-with-headroom source destination protocol payload
      --identification=identification
      --ttl=ttl
      --dont-fragment=dont-fragment

/**
Builds an IPv4 packet with a 20-byte header and $headroom untouched bytes in
  front of it.
*/
build-with-headroom source/ByteArray destination/ByteArray protocol/int payload/PacketView
    --identification/int
    --ttl/int=64
    --dont-fragment/bool=false
    --headroom/int=0 -> ByteArray:
  if source.size != 4 or destination.size != 4 or
      not 0 <= protocol <= 0xff or
      not 0 <= identification <= 0xffff or
      not 0 < ttl <= 0xff or headroom < 0 or
      payload.size > 0xffff - MINIMUM-HEADER-SIZE:
    throw "INVALID_ARGUMENT"
  packet-size := MINIMUM-HEADER-SIZE + payload.size
  result := ByteArray (headroom + packet-size)
  payload.copy-to result --at=(headroom + MINIMUM-HEADER-SIZE)
  write-header result source destination protocol --at=headroom
      --payload-size=payload.size
      --identification=identification
      --ttl=ttl
      --dont-fragment=dont-fragment
  return result

/**
Writes a 20-byte IPv4 header at $at in an owned packet buffer.

The $payload-size bytes after the header must already fit in $buffer and are
  left untouched. Source and destination address storage must not overlap the
  header being written. This is a preparation operation, not an allocation-free
  publication operation: computing the checksum can allocate helper objects.
*/
write-header buffer/ByteArray source/ByteArray destination/ByteArray protocol/int
    --at/int=0 --payload-size/int --identification/int --ttl/int=64
    --dont-fragment/bool=false -> none:
  if source.size != 4 or destination.size != 4 or
      not 0 <= protocol <= 0xff or not 0 <= identification <= 0xffff or
      not 0 < ttl <= 0xff or at < 0 or
      not 0 <= payload-size <= 0xffff - MINIMUM-HEADER-SIZE or
      at + MINIMUM-HEADER-SIZE + payload-size > buffer.size:
    throw "INVALID_ARGUMENT"
  buffer[at] = 0x45
  buffer[at + 1] = 0
  BIG-ENDIAN.put-uint16 buffer (at + 2) (MINIMUM-HEADER-SIZE + payload-size)
  BIG-ENDIAN.put-uint16 buffer (at + 4) identification
  BIG-ENDIAN.put-uint16 buffer (at + 6) (dont-fragment ? 0x4000 : 0)
  buffer[at + 8] = ttl
  buffer[at + 9] = protocol
  BIG-ENDIAN.put-uint16 buffer (at + 10) 0
  buffer.replace (at + 12) source
  buffer.replace (at + 16) destination
  header := PacketView buffer --from=at --to=(at + MINIMUM-HEADER-SIZE)
  BIG-ENDIAN.put-uint16 buffer (at + 10) (internet-checksum header)

/**
Builds one or more no-options IPv4 packets bounded by $mtu.

All fragments share $identification. Non-final payloads end on eight-byte
  boundaries. The caller must prepare and publish the complete output batch
  without committing a partial fragment train after allocation failure.
*/
build-fragments source/ByteArray destination/ByteArray protocol/int payload/PacketView
    --identification/int --ttl/int=64 --mtu/int=1500 --headroom/int=0 -> List:
  if not 68 <= mtu <= 0xffff or payload.size > 0xffff - MINIMUM-HEADER-SIZE:
    throw "INVALID_ARGUMENT"
  count := fragment-count payload.size mtu
  if count == 1:
    return [build-with-headroom source destination protocol payload
        --identification=identification
        --ttl=ttl
        --headroom=headroom]
  chunk := ((mtu - MINIMUM-HEADER-SIZE) / 8) * 8
  result := List count
  index := 0
  offset := 0
  while offset < payload.size:
    end := min payload.size (offset + chunk)
    fragment := build-with-headroom source destination protocol (payload.subview offset --to=end)
        --identification=identification
        --ttl=ttl
        --headroom=headroom
    flags := offset / 8
    if end < payload.size: flags |= 0x2000
    BIG-ENDIAN.put-uint16 fragment (headroom + 6) flags
    BIG-ENDIAN.put-uint16 fragment (headroom + 10) 0
    BIG-ENDIAN.put-uint16 fragment (headroom + 10)
        (internet-checksum (PacketView fragment --from=headroom --to=(headroom + 20)))
    result[index++] = fragment
    offset = end
  if index != count: throw "INVALID_STATE"
  return result

/** Returns the number of no-options IPv4 packets needed for $payload-size. */
fragment-count payload-size/int mtu/int -> int:
  if not 0 <= payload-size <= 0xffff - MINIMUM-HEADER-SIZE or
      not 68 <= mtu <= 0xffff:
    throw "INVALID_ARGUMENT"
  if payload-size + MINIMUM-HEADER-SIZE <= mtu: return 1
  chunk := ((mtu - MINIMUM-HEADER-SIZE) / 8) * 8
  return (payload-size + chunk - 1) / chunk
