// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by an MIT-style license that can be
// found in the lib/LICENSE file.

import ..packet show PacketView
import io show BIG-ENDIAN

HARDWARE-ETHERNET ::= 1
PROTOCOL-IPV4 ::= 0x0800
OPERATION-REQUEST ::= 1
OPERATION-REPLY ::= 2
ARP-IPV4-SIZE ::= 28

/** A structurally valid Ethernet/IPv4 ARP packet view. */
class Packet:
  bytes_/PacketView

  constructor .bytes_:

  hardware-type -> int: return bytes_.uint16 0
  protocol-type -> int: return bytes_.uint16 2
  hardware-size -> int: return bytes_.byte-at 4
  protocol-size -> int: return bytes_.byte-at 5
  operation -> int: return bytes_.uint16 6

  /** Returns whether the sender hardware address equals $address. */
  sender-hardware-equals address/ByteArray -> bool:
    return field-equals_ 8 address

  /** Returns whether the sender protocol address equals $address. */
  sender-protocol-equals address/ByteArray -> bool:
    return field-equals_ 14 address

  /** Returns whether the target hardware address equals $address. */
  target-hardware-equals address/ByteArray -> bool:
    return field-equals_ 18 address

  /** Returns whether the target protocol address equals $address. */
  target-protocol-equals address/ByteArray -> bool:
    return field-equals_ 24 address

  /** Returns a copy of the sender hardware address. */
  sender-hardware -> ByteArray: return (bytes_.subview 8 --to=14).copy

  /** Returns a copy of the sender protocol address. */
  sender-protocol -> ByteArray: return (bytes_.subview 14 --to=18).copy

  /** Returns a copy of the target hardware address. */
  target-hardware -> ByteArray: return (bytes_.subview 18 --to=24).copy

  /** Returns a copy of the target protocol address. */
  target-protocol -> ByteArray: return (bytes_.subview 24 --to=28).copy

  field-equals_ offset/int expected/ByteArray -> bool:
    expected.size.repeat: | index |
      if (bytes_.byte-at (offset + index)) != expected[index]: return false
    return true

/** Parses the fixed Ethernet/IPv4 ARP form used by this stack slice. */
parse bytes/PacketView -> Packet?:
  if bytes.size < ARP-IPV4-SIZE: return null
  return Packet (bytes.subview 0 --to=ARP-IPV4-SIZE)

/** Builds an Ethernet/IPv4 ARP request. */
build-request local-hardware/ByteArray local-protocol/ByteArray target-protocol/ByteArray -> ByteArray:
  if local-hardware.size != 6 or local-protocol.size != 4 or target-protocol.size != 4:
    throw "INVALID_ARGUMENT"
  result := ByteArray ARP-IPV4-SIZE
  BIG-ENDIAN.put-uint16 result 0 HARDWARE-ETHERNET
  BIG-ENDIAN.put-uint16 result 2 PROTOCOL-IPV4
  result[4] = 6
  result[5] = 4
  BIG-ENDIAN.put-uint16 result 6 OPERATION-REQUEST
  result.replace 8 local-hardware
  result.replace 14 local-protocol
  result.replace 18 #[0, 0, 0, 0, 0, 0]
  result.replace 24 target-protocol
  return result

/** Builds an ARP reply to $request using the local addresses. */
build-reply request/Packet local-hardware/ByteArray local-protocol/ByteArray -> ByteArray:
  if local-hardware.size != 6 or local-protocol.size != 4:
    throw "INVALID_ARGUMENT"
  result := ByteArray ARP-IPV4-SIZE
  BIG-ENDIAN.put-uint16 result 0 HARDWARE-ETHERNET
  BIG-ENDIAN.put-uint16 result 2 PROTOCOL-IPV4
  result[4] = 6
  result[5] = 4
  BIG-ENDIAN.put-uint16 result 6 OPERATION-REPLY
  result.replace 8 local-hardware
  result.replace 14 local-protocol
  result.replace 18 request.sender-hardware
  result.replace 24 request.sender-protocol
  return result
