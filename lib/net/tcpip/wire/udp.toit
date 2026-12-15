// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by an MIT-style license that can be
// found in the lib/LICENSE file.

import ..checksum show InternetChecksum ipv6-checksum
import ..packet show PacketView
import io show BIG-ENDIAN

HEADER-SIZE ::= 8
PROTOCOL-NUMBER ::= 17

/** A structurally valid UDP datagram view. */
class Packet:
  bytes_/PacketView
  length/int

  constructor .bytes_ .length:

  source-port -> int: return bytes_.uint16 0
  destination-port -> int: return bytes_.uint16 2
  checksum -> int: return bytes_.uint16 6

  /** Returns the payload trimmed to the UDP length. */
  payload -> PacketView: return bytes_.subview HEADER-SIZE --to=length

  /** Validates the UDP checksum, allowing omission only for IPv4. */
  checksum-valid source/ByteArray destination/ByteArray -> bool:
    if source.size != destination.size or (source.size != 4 and source.size != 16): return false
    if checksum == 0: return source.size == 4
    computed := checksum-for_ source destination (bytes_.subview 0 --to=length)
    return computed == 0

/** Parses UDP length bounds, returning null if the datagram is malformed. */
parse bytes/PacketView -> Packet?:
  if bytes.size < HEADER-SIZE: return null
  length := bytes.uint16 4
  if length < HEADER-SIZE or length > bytes.size: return null
  return Packet bytes length

/** Builds a UDP datagram with a mandatory outgoing checksum. */
build source/ByteArray destination/ByteArray source-port/int destination-port/int
    payload/PacketView -> ByteArray:
  return build-with-headroom source destination source-port destination-port payload

/**
Builds a UDP datagram preceded by $headroom untouched bytes.

The payload is copied once into the returned owned buffer. Length and checksum
  cover only the UDP datagram, excluding its reserved headroom.
*/
build-with-headroom source/ByteArray destination/ByteArray source-port/int destination-port/int
    payload/PacketView --headroom/int=0 -> ByteArray:
  if payload.size > 0xffff - HEADER-SIZE or headroom < 0: throw "INVALID_ARGUMENT"
  result := ByteArray (headroom + HEADER-SIZE + payload.size)
  write result source destination source-port destination-port payload --at=headroom
  return result

/** Writes one checksummed UDP datagram into $buffer starting at $at. */
write buffer/ByteArray source/ByteArray destination/ByteArray source-port/int destination-port/int
    payload/PacketView --at/int=0 -> none:
  length := HEADER-SIZE + payload.size
  if source.size != destination.size or (source.size != 4 and source.size != 16) or
      not 0 <= source-port <= 0xffff or not 0 <= destination-port <= 0xffff or
      length > 0xffff or at < 0 or at > buffer.size - length:
    throw "INVALID_ARGUMENT"
  BIG-ENDIAN.put-uint16 buffer at source-port
  BIG-ENDIAN.put-uint16 buffer (at + 2) destination-port
  BIG-ENDIAN.put-uint16 buffer (at + 4) length
  BIG-ENDIAN.put-uint16 buffer (at + 6) 0
  payload.copy-to buffer --at=(at + HEADER-SIZE)
  checksum := checksum-for_ source destination (PacketView buffer --from=at --to=(at + length))
  BIG-ENDIAN.put-uint16 buffer (at + 6) (checksum == 0 ? 0xffff : checksum)

checksum-for_ source/ByteArray destination/ByteArray datagram/PacketView -> int:
  if source.size == 16: return ipv6-checksum source destination PROTOCOL-NUMBER datagram
  checksum := InternetChecksum
  checksum.add (PacketView source)
  checksum.add (PacketView destination)
  checksum.add-byte 0
  checksum.add-byte PROTOCOL-NUMBER
  checksum.add-uint16 datagram.size
  checksum.add datagram
  return checksum.value
