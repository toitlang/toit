// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by an MIT-style license that can be
// found in the lib/LICENSE file.

import ..checksum show internet-checksum
import ..packet show PacketView
import io show BIG-ENDIAN

TYPE-ECHO-REPLY ::= 0
TYPE-DESTINATION-UNREACHABLE ::= 3
TYPE-SOURCE-QUENCH ::= 4
TYPE-TIME-EXCEEDED ::= 11
TYPE-PARAMETER-PROBLEM ::= 12
TYPE-ECHO-REQUEST ::= 8
ECHO-HEADER-SIZE ::= 8

/** A structurally valid ICMPv4 message view. */
class Packet:
  bytes_/PacketView

  constructor .bytes_:

  type -> int: return bytes_.byte-at 0
  code -> int: return bytes_.byte-at 1

  /** Returns true when the message checksum is valid. */
  checksum-valid -> bool: return (internet-checksum bytes_) == 0

  /** Returns an owned copy of the whole message. */
  copy -> ByteArray: return bytes_.copy

  /** Returns the quoted packet prefix of an ICMP error, or null. */
  error-quote -> PacketView?:
    if (type != TYPE-DESTINATION-UNREACHABLE and
        type != TYPE-TIME-EXCEEDED and
        type != TYPE-PARAMETER-PROBLEM) or bytes_.size < 8:
      return null
    return bytes_.subview 8

  /**
  Returns the reported nonzero next-hop MTU, or null when absent or zero.

  This is syntactic decoding only, not PMTU plausibility validation.
  */
  next-hop-mtu -> int?:
    if type != TYPE-DESTINATION-UNREACHABLE or code != 4: return null
    mtu := bytes_.uint16 6
    return mtu == 0 ? null : mtu

/** Parses an ICMPv4 message with at least an Echo header. */
parse bytes/PacketView -> Packet?:
  if bytes.size < ECHO-HEADER-SIZE: return null
  return Packet bytes

/** Builds an Echo Reply preserving identifier, sequence, and payload. */
build-echo-reply request/Packet -> ByteArray:
  result := request.copy
  result[0] = TYPE-ECHO-REPLY
  result[1] = 0
  BIG-ENDIAN.put-uint16 result 2 0
  checksum := internet-checksum (PacketView result)
  BIG-ENDIAN.put-uint16 result 2 checksum
  return result

/** Builds an ICMPv4 Time Exceeded message around the original $quote. */
build-time-exceeded quote/PacketView --code/int=1 -> ByteArray:
  if not 0 <= code <= 1: throw "INVALID_ARGUMENT"
  result := build-destination-unreachable quote --code=code
  result[0] = TYPE-TIME-EXCEEDED
  BIG-ENDIAN.put-uint16 result 2 0
  BIG-ENDIAN.put-uint16 result 2 (internet-checksum (PacketView result))
  return result

/** Builds an ICMPv4 Destination Unreachable message around $quote. */
build-destination-unreachable quote/PacketView --code/int=3 -> ByteArray:
  if not 0 <= code <= 0xff: throw "INVALID_ARGUMENT"
  result := ByteArray (8 + quote.size)
  result[0] = TYPE-DESTINATION-UNREACHABLE
  result[1] = code
  BIG-ENDIAN.put-uint16 result 2 0
  BIG-ENDIAN.put-uint16 result 4 0
  BIG-ENDIAN.put-uint16 result 6 0
  quote.copy-to result --at=8
  BIG-ENDIAN.put-uint16 result 2 (internet-checksum (PacketView result))
  return result
