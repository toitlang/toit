// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by an MIT-style license that can be
// found in the lib/LICENSE file.

import ..packet show PacketView
import io show BIG-ENDIAN

OP-REQUEST ::= 1
OP-REPLY ::= 2
HARDWARE-ETHERNET ::= 1
FIXED-SIZE ::= 236
OPTIONS-OFFSET ::= 240
MINIMUM-MESSAGE-SIZE ::= 300
MAGIC-COOKIE ::= 0x63825363

MESSAGE-DISCOVER ::= 1
MESSAGE-OFFER ::= 2
MESSAGE-REQUEST ::= 3
MESSAGE-DECLINE ::= 4
MESSAGE-ACK ::= 5
MESSAGE-NAK ::= 6
MESSAGE-RELEASE ::= 7
MESSAGE-INFORM ::= 8

OPTION-PAD ::= 0
OPTION-SUBNET-MASK ::= 1
OPTION-ROUTER ::= 3
OPTION-DNS-SERVER ::= 6
OPTION-HOSTNAME ::= 12
OPTION-REQUESTED-ADDRESS ::= 50
OPTION-LEASE-TIME ::= 51
OPTION-OVERLOAD ::= 52
OPTION-MESSAGE-TYPE ::= 53
OPTION-SERVER-IDENTIFIER ::= 54
OPTION-PARAMETER-REQUEST-LIST ::= 55
OPTION-MAXIMUM-MESSAGE-SIZE ::= 57
OPTION-RENEWAL-TIME ::= 58
OPTION-REBINDING-TIME ::= 59
OPTION-CLIENT-IDENTIFIER ::= 61
OPTION-CLASSLESS-STATIC-ROUTE ::= 121
OPTION-END ::= 255

ZERO-ADDRESS_ ::= #[0, 0, 0, 0]
BROADCAST-ADDRESS_ ::= #[255, 255, 255, 255]

/** A structurally valid DHCPv4 packet with RFC 3396 option concatenation. */
class Packet:
  bytes_/PacketView
  option-regions_/List

  constructor .bytes_ .option-regions_:

  op -> int: return bytes_.byte-at 0
  hardware-type -> int: return bytes_.byte-at 1
  hardware-length -> int: return bytes_.byte-at 2
  hops -> int: return bytes_.byte-at 3
  transaction-id -> int: return bytes_.uint32 4
  seconds -> int: return bytes_.uint16 8
  flags -> int: return bytes_.uint16 10

  client-address -> ByteArray: return (bytes_.subview 12 --to=16).copy
  your-address -> ByteArray: return (bytes_.subview 16 --to=20).copy
  server-address -> ByteArray: return (bytes_.subview 20 --to=24).copy
  relay-address -> ByteArray: return (bytes_.subview 24 --to=28).copy
  client-hardware-address -> ByteArray:
    length := min hardware-length 16
    return (bytes_.subview 28 --to=(28 + length)).copy

  /** Returns all instances of $code concatenated in wire order, or null. */
  option code/int -> ByteArray?:
    if code <= OPTION-PAD or code >= OPTION-END: throw "INVALID_ARGUMENT"
    total := 0
    found := false
    option-regions_.do: | region/PacketView |
      offset := 0
      while offset < region.size:
        candidate := region.byte-at offset
        offset++
        if candidate == OPTION-PAD: continue
        if candidate == OPTION-END: break
        length := region.byte-at offset
        offset++
        if candidate == code:
          found = true
          total += length
        offset += length
    if not found: return null
    result := ByteArray total
    write := 0
    option-regions_.do: | region/PacketView |
      offset := 0
      while offset < region.size:
        candidate := region.byte-at offset
        offset++
        if candidate == OPTION-PAD: continue
        if candidate == OPTION-END: break
        length := region.byte-at offset
        offset++
        if candidate == code:
          (region.subview offset --to=(offset + length)).copy-to result --at=write
          write += length
        offset += length
    return result

  /** Returns a one-byte option, or null if absent or malformed. */
  option-uint8 code/int -> int?:
    value := option code
    return value and value.size == 1 ? value[0] : null

  /** Returns a network-order two-byte integer option, or null. */
  option-uint16 code/int -> int?:
    value := option code
    return value and value.size == 2 ? BIG-ENDIAN.uint16 value 0 : null

  /** Returns a network-order four-byte integer option, or null. */
  option-uint32 code/int -> int?:
    value := option code
    return value and value.size == 4 ? BIG-ENDIAN.uint32 value 0 : null

  /** Returns a single IPv4-address option, or null. */
  option-address code/int -> ByteArray?:
    value := option code
    return value and value.size == 4 ? value : null

  /** Returns an IPv4-address list option, or null if absent or malformed. */
  option-addresses code/int -> List?:
    value := option code
    if not value: return null
    if value.size == 0 or value.size % 4 != 0: return null
    result := []
    (value.size / 4).repeat: | index |
      result.add value[(index * 4)..(index * 4 + 4)]
    return result

  /** Returns whether the BOOTP chaddr prefix equals $hardware-address. */
  client-hardware-equals hardware-address/ByteArray -> bool:
    if hardware-address.size != hardware-length or hardware-length > 16:
      return false
    hardware-address.size.repeat: | index |
      if (bytes_.byte-at (28 + index)) != hardware-address[index]: return false
    return true

/** Parses and fully validates DHCP option-region bounds. */
parse bytes/PacketView -> Packet?:
  if bytes.size < OPTIONS-OFFSET: return null
  if (bytes.uint32 FIXED-SIZE) != MAGIC-COOKIE: return null
  primary := bytes.subview OPTIONS-OFFSET
  if not validate-options_ primary: return null
  primary-regions := [primary]
  temporary := Packet bytes primary-regions
  overload-bytes := temporary.option OPTION-OVERLOAD
  overload := 0
  if overload-bytes:
    if overload-bytes.size != 1: return null
    overload = overload-bytes[0]
    if overload == 0 or (overload & ~3) != 0: return null
  regions := [primary]
  if (overload & 1) != 0:
    file := bytes.subview 108 --to=236
    if not validate-options_ file: return null
    regions.add file
  if (overload & 2) != 0:
    server-name := bytes.subview 44 --to=108
    if not validate-options_ server-name: return null
    regions.add server-name
  return Packet bytes regions

/**
Builds a bounded Ethernet DHCP client message.

The result is padded to 300 bytes as required for broadly interoperable BOOTP
  forwarding. A caller-supplied stable client identifier, or an Ethernet
  identifier by default, and maximum-message-size option are always included.
*/
build-client message-type/int hardware-address/ByteArray transaction-id/int
    --client-address/ByteArray=ZERO-ADDRESS_
    --client-identifier/ByteArray?=null
    --requested-address/ByteArray?=null
    --server-identifier/ByteArray?=null
    --seconds/int=0
    --broadcast/bool=true
    --hostname/string?=null -> ByteArray:
  if hostname and not 1 <= hostname.size <= 63: hostname = null
  if not MESSAGE-DISCOVER <= message-type <= MESSAGE-INFORM or
      hardware-address.size != 6 or
      not 0 <= transaction-id <= 0xffff_ffff or
      not 0 <= seconds <= 0xffff or
      client-address.size != 4 or
      (client-identifier and
        (not 2 <= client-identifier.size <= 255)) or
      (requested-address and requested-address.size != 4) or
      (server-identifier and server-identifier.size != 4):
    throw "INVALID_ARGUMENT"
  client-id-size := client-identifier ? client-identifier.size : 7
  result := ByteArray (client-message-size_ client-id-size
      --requested-address=(requested-address != null)
      --server-identifier=(server-identifier != null)
      --hostname-size=(hostname ? hostname.size : 0))
  result[0] = OP-REQUEST
  result[1] = HARDWARE-ETHERNET
  result[2] = 6
  BIG-ENDIAN.put-uint32 result 4 transaction-id
  BIG-ENDIAN.put-uint16 result 8 seconds
  if broadcast: BIG-ENDIAN.put-uint16 result 10 0x8000
  result.replace 12 client-address
  result.replace 28 hardware-address
  BIG-ENDIAN.put-uint32 result FIXED-SIZE MAGIC-COOKIE
  offset := OPTIONS-OFFSET
  offset = write-option_ result offset OPTION-MESSAGE-TYPE #[message-type]
  client-id := client-identifier
  if not client-id:
    client-id = ByteArray 7
    client-id[0] = HARDWARE-ETHERNET
    client-id.replace 1 hardware-address
  offset = write-option_ result offset OPTION-CLIENT-IDENTIFIER client-id
  offset = write-option_ result offset OPTION-MAXIMUM-MESSAGE-SIZE #[2, 64]
  offset = write-option_ result offset OPTION-PARAMETER-REQUEST-LIST
      #[OPTION-SUBNET-MASK, OPTION-ROUTER, OPTION-DNS-SERVER,
        OPTION-LEASE-TIME, OPTION-SERVER-IDENTIFIER,
        OPTION-RENEWAL-TIME, OPTION-REBINDING-TIME,
        OPTION-CLASSLESS-STATIC-ROUTE]
  if requested-address:
    offset = write-option_ result offset OPTION-REQUESTED-ADDRESS requested-address
  if server-identifier:
    offset = write-option_ result offset OPTION-SERVER-IDENTIFIER server-identifier
  if hostname:
    offset = write-option_ result offset OPTION-HOSTNAME hostname.to-byte-array
  result[offset] = OPTION-END
  return result

// Shares exact sizing with station MTU admission. The selecting REQUEST and
// DECLINE carry both optional addresses and are the largest client messages.
client-message-size_ client-id-size/int
    --requested-address/bool=false --server-identifier/bool=false
    --hostname-size/int=0 -> int:
  if not 2 <= client-id-size <= 255: throw "INVALID_ARGUMENT"
  option-size := 3 + (2 + client-id-size) + 4 + 10 + 1
  if requested-address: option-size += 6
  if server-identifier: option-size += 6
  if hostname-size > 0: option-size += 2 + hostname-size
  return max MINIMUM-MESSAGE-SIZE (OPTIONS-OFFSET + option-size)

/**
Builds one direct-link DHCP server reply from a validated client request.

The client identifier is echoed as required by RFC 6842.  Configuration
  options are included only when supplied; lease timers are omitted for NAK
  and INFORM replies by passing a null $lease-seconds.

Server replies leave secs and the unconfigured bootstrap-server address zero.
  Only ACK echoes the client's ciaddr; NAK always leaves yiaddr zero.

Disabling $echo-client-identifier is only for a reconstructed request whose
  synthetic identifier was not supplied by the client on the wire.
*/
build-server message-type/int request/Packet server-identifier/ByteArray
    --your-address/ByteArray=ZERO-ADDRESS_
    --subnet-mask/ByteArray?=null
    --routers/List=[]
    --dns-servers/List=[]
    --lease-seconds/int?=null
    --renewal-seconds/int?=null
    --rebinding-seconds/int?=null
    --echo-client-identifier/bool=true -> ByteArray:
  if message-type != MESSAGE-OFFER and message-type != MESSAGE-ACK and
      message-type != MESSAGE-NAK:
    throw "INVALID_ARGUMENT"
  if request.op != OP-REQUEST or request.hardware-type != HARDWARE-ETHERNET or
      request.hardware-length != 6 or server-identifier.size != 4 or
      your-address.size != 4 or (subnet-mask and subnet-mask.size != 4) or
      routers.size > 4 or dns-servers.size > 4 or
      (lease-seconds and (not 0 < lease-seconds <= 0xffff_ffff)) or
      (renewal-seconds and (not 0 < renewal-seconds <= 0xffff_ffff)) or
      (rebinding-seconds and
        (not 0 < rebinding-seconds <= 0xffff_ffff)):
    throw "INVALID_ARGUMENT"
  routers.do: | address/ByteArray |
    if address.size != 4: throw "INVALID_ARGUMENT"
  dns-servers.do: | address/ByteArray |
    if address.size != 4: throw "INVALID_ARGUMENT"
  if not lease-seconds and (renewal-seconds or rebinding-seconds):
    throw "INVALID_ARGUMENT"

  client-id := echo-client-identifier ? (request.option OPTION-CLIENT-IDENTIFIER) : null
  options-size := 3 + 6 + 1
  if client-id: options-size += 2 + client-id.size
  if subnet-mask: options-size += 6
  if not routers.is-empty: options-size += 2 + routers.size * 4
  if not dns-servers.is-empty: options-size += 2 + dns-servers.size * 4
  if lease-seconds: options-size += 6
  if renewal-seconds: options-size += 6
  if rebinding-seconds: options-size += 6
  result := ByteArray (max MINIMUM-MESSAGE-SIZE (OPTIONS-OFFSET + options-size))
  result[0] = OP-REPLY
  result[1] = HARDWARE-ETHERNET
  result[2] = 6
  BIG-ENDIAN.put-uint32 result 4 request.transaction-id
  // Server replies have zero secs; only ACK echoes ciaddr (RFC 2131 table 3).
  BIG-ENDIAN.put-uint16 result 10 request.flags
  if message-type == MESSAGE-ACK: result.replace 12 request.client-address
  if message-type != MESSAGE-NAK: result.replace 16 your-address
  // No bootstrap server is configured. siaddr is not the DHCP server ID;
  // that address is carried separately in option 54, including for NAK.
  result.replace 28 request.client-hardware-address
  BIG-ENDIAN.put-uint32 result FIXED-SIZE MAGIC-COOKIE

  offset := OPTIONS-OFFSET
  offset = write-option_ result offset OPTION-MESSAGE-TYPE #[message-type]
  offset = write-option_ result offset OPTION-SERVER-IDENTIFIER server-identifier
  if client-id:
    offset = write-option_ result offset OPTION-CLIENT-IDENTIFIER client-id
  if subnet-mask:
    offset = write-option_ result offset OPTION-SUBNET-MASK subnet-mask
  if not routers.is-empty:
    offset = write-address-list-option_ result offset OPTION-ROUTER routers
  if not dns-servers.is-empty:
    offset = write-address-list-option_ result offset OPTION-DNS-SERVER dns-servers
  if lease-seconds:
    offset = write-uint32-option_ result offset OPTION-LEASE-TIME lease-seconds
  if renewal-seconds:
    offset = write-uint32-option_ result offset OPTION-RENEWAL-TIME renewal-seconds
  if rebinding-seconds:
    offset = write-uint32-option_ result offset OPTION-REBINDING-TIME rebinding-seconds
  result[offset] = OPTION-END
  return result

validate-options_ region/PacketView -> bool:
  offset := 0
  while offset < region.size:
    code := region.byte-at offset
    offset++
    if code == OPTION-PAD: continue
    if code == OPTION-END: return true
    if offset >= region.size: return false
    length := region.byte-at offset
    offset++
    if length > region.size - offset: return false
    offset += length
  return true

write-option_ output/ByteArray offset/int code/int value/ByteArray -> int:
  if not OPTION-PAD < code < OPTION-END or value.size > 255 or
      offset + 2 + value.size >= output.size:
    throw "INVALID_ARGUMENT"
  output[offset] = code
  output[offset + 1] = value.size
  output.replace (offset + 2) value
  return offset + 2 + value.size

write-uint32-option_ output/ByteArray offset/int code/int value/int -> int:
  bytes := ByteArray 4
  BIG-ENDIAN.put-uint32 bytes 0 value
  return write-option_ output offset code bytes

write-address-list-option_ output/ByteArray offset/int code/int addresses/List -> int:
  bytes := ByteArray (addresses.size * 4)
  addresses.size.repeat: | index |
    bytes.replace (index * 4) addresses[index]
  return write-option_ output offset code bytes
