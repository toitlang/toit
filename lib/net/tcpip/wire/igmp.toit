// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by an MIT-style license that can be
// found in the lib/LICENSE file.

import io show BIG-ENDIAN
import ..checksum show internet-checksum
import ..configuration show valid-unicast-ipv4-address
import ..packet show PacketView
import .ipv4 as ipv4

TYPE-QUERY ::= 0x11
TYPE-REPORT-V1 ::= 0x12
TYPE-REPORT-V2 ::= 0x16
TYPE-LEAVE ::= 0x17
HEADER-SIZE ::= 8
ALL-SYSTEMS ::= 0xe000_0001
ALL-ROUTERS ::= 0xe000_0002

/** Returns whether $group is an IPv4 multicast address key. */
is-group group/int -> bool: return 0xe000_0000 <= group <= 0xefff_ffff

/** Converts an IPv4 address key to owned network-order bytes. */
address-bytes address/int -> ByteArray:
  if not 0 <= address <= 0xffff_ffff: throw "INVALID_ARGUMENT"
  result := ByteArray 4
  BIG-ENDIAN.put-uint32 result 0 address
  return result

/** Maps $group to its RFC 1112 Ethernet multicast address. */
ethernet-address group/int -> ByteArray:
  if not is-group group: throw "INVALID_ARGUMENT"
  return #[1, 0, 0x5e, (group >> 16) & 0x7f, (group >> 8) & 0xff, group & 0xff]

/** A structurally valid, borrowed IGMPv1/v2 message view. */
class Packet:
  bytes_/PacketView

  constructor .bytes_:

  type -> int: return bytes_.byte-at 0
  max-response-time -> int: return bytes_.byte-at 1
  group -> int: return bytes_.uint32 4

  /** Validates the checksum over the whole IP payload, including extensions. */
  checksum-valid -> bool: return (internet-checksum bytes_) == 0

  /** Returns whether the recognized message has a valid group and checksum. */
  valid -> bool:
    if type == TYPE-QUERY:
      if group != 0 and not is-group group: return false
    else if type == TYPE-REPORT-V1 or type == TYPE-REPORT-V2 or type == TYPE-LEAVE:
      if not is-group group: return false
    else:
      return false
    return checksum-valid

/** Parses the minimum IGMP header without rejecting future trailing fields. */
parse bytes/PacketView -> Packet?:
  if bytes.size < HEADER-SIZE: return null
  return Packet bytes

/** Builds a query, report, or leave with its complete IGMP checksum. */
build type/int group/int --max-response-time/int=0 -> ByteArray:
  if not 0 <= max-response-time <= 255: throw "INVALID_ARGUMENT"
  if type == TYPE-QUERY:
    if group != 0 and not is-group group: throw "INVALID_ARGUMENT"
  else if type == TYPE-REPORT-V1 or type == TYPE-REPORT-V2 or type == TYPE-LEAVE:
    if not is-group group or max-response-time != 0: throw "INVALID_ARGUMENT"
  else:
    throw "INVALID_ARGUMENT"
  result := ByteArray HEADER-SIZE
  result[0] = type
  result[1] = max-response-time
  BIG-ENDIAN.put-uint32 result 4 group
  BIG-ENDIAN.put-uint16 result 2 (internet-checksum (PacketView result))
  return result

/**
Builds a host report or leave in an IPv4 packet with TTL one and Router Alert.

Reports target $group; leaves target all routers. This does not publish output
  or consume an IP identification on behalf of the caller.
*/
build-ipv4 source/ByteArray type/int group/int --identification/int -> ByteArray:
  if not valid-unicast-ipv4-address source or
      (type != TYPE-REPORT-V1 and type != TYPE-REPORT-V2 and type != TYPE-LEAVE):
    throw "INVALID_ARGUMENT"
  payload := build type group
  destination := address-bytes (type == TYPE-LEAVE ? ALL-ROUTERS : group)
  result := ByteArray 32
  ipv4.write-header result source destination ipv4.PROTOCOL-IGMP
      --payload-size=12
      --identification=identification
      --ttl=1
  result[0] = 0x46
  result[20] = 0x94
  result[21] = 4
  result.replace 24 payload
  BIG-ENDIAN.put-uint16 result 10 0
  BIG-ENDIAN.put-uint16 result 10 (internet-checksum (PacketView result --to=24))
  return result
