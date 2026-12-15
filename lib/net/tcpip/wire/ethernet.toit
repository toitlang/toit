// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by an MIT-style license that can be
// found in the lib/LICENSE file.

import ..packet show PacketView
import io show BIG-ENDIAN

ETHERTYPE-IPV4 ::= 0x0800
ETHERTYPE-ARP ::= 0x0806
ETHERTYPE-IPV6 ::= 0x86dd
ETHERNET-HEADER-SIZE ::= 14

/** A validated view of an Ethernet II frame. */
class EthernetFrame:
  bytes_/PacketView

  constructor .bytes_:

  /** Returns the EtherType field. */
  ether-type -> int:
    at := bytes_.from_ + 12
    return bytes_.data_[at] << 8 | bytes_.data_[at + 1]

  /** Returns the frame payload, including possible Ethernet padding. */
  payload -> PacketView: return bytes_.subview ETHERNET-HEADER-SIZE

  /** Returns whether the destination hardware address equals $address. */
  destination-equals address/ByteArray -> bool:
    return address-equals_ 0 address

  /** Returns whether the source hardware address equals $address. */
  source-equals address/ByteArray -> bool:
    return address-equals_ 6 address

  /** Returns a copy of the destination hardware address. */
  destination -> ByteArray:
    return (bytes_.subview 0 --to=6).copy

  /** Returns whether the destination is in the IPv4 multicast MAC range. */
  destination-is-ipv4-multicast -> bool:
    return (bytes_.byte-at 0) == 1 and (bytes_.byte-at 1) == 0 and
        (bytes_.byte-at 2) == 0x5e and (bytes_.byte-at 3) < 128

  /** Returns a copy of the source hardware address. */
  source -> ByteArray:
    return (bytes_.subview 6 --to=12).copy

  address-equals_ offset/int address/ByteArray -> bool:
    if address.size != 6: return false
    data := bytes_.data_
    at := bytes_.from_ + offset
    return data[at] == address[0] and data[at + 1] == address[1] and
        data[at + 2] == address[2] and data[at + 3] == address[3] and
        data[at + 4] == address[4] and data[at + 5] == address[5]

/** Parses an Ethernet II frame, returning null when the header is truncated. */
parse frame/PacketView -> EthernetFrame?:
  if frame.size < ETHERNET-HEADER-SIZE: return null
  return EthernetFrame frame

/** Builds an Ethernet II frame around $payload. */
build destination/ByteArray source/ByteArray ether-type/int payload/PacketView -> ByteArray:
  if destination.size != 6 or source.size != 6: throw "INVALID_ARGUMENT"
  result := ByteArray (ETHERNET-HEADER-SIZE + payload.size)
  write-header result destination source ether-type
  payload.copy-to result --at=ETHERNET-HEADER-SIZE
  return result

/** Writes an Ethernet II header into $frame at $at. */
write-header frame/ByteArray destination/ByteArray source/ByteArray ether-type/int
    --at/int=0 -> none:
  if destination.size != 6 or source.size != 6 or
      not 0 <= ether-type <= 0xffff or
      not 0 <= at <= frame.size - ETHERNET-HEADER-SIZE:
    throw "INVALID_ARGUMENT"
  frame.replace at destination
  frame.replace (at + 6) source
  BIG-ENDIAN.put-uint16 frame (at + 12) ether-type
