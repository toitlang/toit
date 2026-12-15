// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by an MIT-style license that can be
// found in the lib/LICENSE file.

import io

MAX-GATEWAYS ::= 4
MAX-DNS-SERVERS ::= 4
MAX-ROUTES ::= 8

/** One bounded IPv4 route whose next hop must be on the local link. */
class Ipv4Route:
  network/ByteArray
  prefix-length/int
  next-hop/ByteArray

  constructor network/ByteArray .prefix-length next-hop/ByteArray:
    if network.size != 4 or not 0 <= prefix-length <= 32 or
        not valid-unicast-ipv4-address next-hop:
      throw "INVALID_ARGUMENT"
    host-bits := 32 - prefix-length
    mask := -1 << host-bits
    if ((ipv4-key network) & mask) != (ipv4-key network):
      throw "INVALID_ARGUMENT"
    this.network = copy-bytes_ network
    this.next-hop = copy-bytes_ next-hop

  /** Returns whether $address belongs to this route's destination prefix. */
  matches address/ByteArray -> bool:
    if address.size != 4: return false
    host-bits := 32 - prefix-length
    mask := -1 << host-bits
    return ((ipv4-key address) & mask) == (ipv4-key network)

  copy -> Ipv4Route:
    return Ipv4Route network prefix-length next-hop

/** The result of selecting an IPv4 route on a single interface. */
class Ipv4RouteSelection:
  source-address/ByteArray
  next-hop/ByteArray
  next-hop-key/int
  mtu/int

  constructor source/ByteArray next-hop/ByteArray .mtu:
    source-address = copy-bytes_ source
    this.next-hop = copy-bytes_ next-hop
    next-hop-key = ipv4-key next-hop

/** An immutable IPv4 address, connected route, and bounded default routes. */
class Ipv4Configuration:
  address/ByteArray
  /** The interface address as a 32-bit key. */
  address-key/int
  prefix-length/int
  gateways/List
  dns-servers/List
  routes/List

  constructor address/ByteArray .prefix-length
      --gateways/List=[]
      --dns-servers/List=[]
      --routes/List=[]:
    if not valid-unicast-ipv4-address address or
        not 0 <= prefix-length <= 32 or
        gateways.size > MAX-GATEWAYS or dns-servers.size > MAX-DNS-SERVERS or
        routes.size > MAX-ROUTES:
      throw "INVALID_ARGUMENT"
    if prefix-length <= 30:
      host-bits := 32 - prefix-length
      host-mask := (1 << host-bits) - 1
      host := (ipv4-key address) & host-mask
      if host == 0 or host == host-mask: throw "INVALID_ARGUMENT"

    this.address = copy-bytes_ address
    address-key = ipv4-key address
    this.gateways = copy-addresses_ gateways
    this.dns-servers = copy-addresses_ dns-servers
    this.routes = copy-routes_ routes
    this.gateways.do: | gateway/ByteArray |
      if not is-on-link-unicast gateway: throw "INVALID_ARGUMENT"
    this.dns-servers.do: | server/ByteArray |
      if not valid-unicast-ipv4-address server: throw "INVALID_ARGUMENT"
    this.routes.do: | route/Ipv4Route |
      if not is-on-link-unicast route.next-hop: throw "INVALID_ARGUMENT"

  /** Whether the address $key is a limited or connected-subnet broadcast. */
  is-local-broadcast-key key/int -> bool:
    if key == 0xffff_ffff: return true
    if prefix-length > 30: return false
    host-mask := (1 << (32 - prefix-length)) - 1
    return key == (address-key | host-mask)

  /** Whether the address $candidate-key can be accepted as an IPv4 packet source. */
  is-valid-source-key candidate-key/int -> bool:
    first := candidate-key >> 24
    if first == 0 or first >= 224 or first == 127: return false
    local-key := address-key
    if candidate-key == local-key: return false
    if prefix-length > 30: return true
    host-bits := 32 - prefix-length
    host-mask := (1 << host-bits) - 1
    network-mask := -1 << host-bits
    if (candidate-key & network-mask) != (local-key & network-mask): return true
    host := candidate-key & host-mask
    return host != 0 and host != host-mask

  /** Returns a private copy suitable for crossing an ownership boundary. */
  copy -> Ipv4Configuration:
    return Ipv4Configuration
        address
        prefix-length
        --gateways=gateways
        --dns-servers=dns-servers
        --routes=routes

  /** Returns whether $candidate is a usable peer on the connected subnet. */
  is-on-link-unicast candidate/ByteArray -> bool:
    if not valid-unicast-ipv4-address candidate: return false
    candidate-key := ipv4-key candidate
    local-key := ipv4-key address
    if candidate-key == local-key: return false
    host-bits := 32 - prefix-length
    host-mask := host-bits == 0 ? 0 : (1 << host-bits) - 1
    network-mask := -1 << host-bits
    if (candidate-key & network-mask) != (local-key & network-mask): return false
    if prefix-length <= 30:
      host := candidate-key & host-mask
      if host == 0 or host == host-mask: return false
    return true

  /** Returns whether $candidate is a limited or connected-subnet broadcast. */
  is-local-broadcast candidate/ByteArray -> bool:
    if candidate.size != 4: return false
    key := ipv4-key candidate
    if key == 0xffff_ffff: return true
    // Point-to-point and host routes have no directed broadcast address.
    if prefix-length > 30: return false
    host-mask := (1 << (32 - prefix-length)) - 1
    return key == (address-key | host-mask)

  /** Returns whether $candidate can be accepted as an IPv4 packet source. */
  is-valid-source candidate/ByteArray -> bool:
    if not valid-unicast-ipv4-address candidate or candidate[0] == 127:
      return false
    candidate-key := ipv4-key candidate
    local-key := ipv4-key address
    if candidate-key == local-key: return false
    if prefix-length > 30: return true
    host-bits := 32 - prefix-length
    host-mask := (1 << host-bits) - 1
    network-mask := -1 << host-bits
    if (candidate-key & network-mask) != (local-key & network-mask): return true
    host := candidate-key & host-mask
    return host != 0 and host != host-mask

  /**
  Selects the connected route or the first configured default gateway.

  Returning null means no route. The destination itself is the ARP next hop
    for the connected route; an off-link destination is never put in ARP.
  */
  select-route destination/ByteArray mtu/int -> Ipv4RouteSelection?:
    if not 68 <= mtu <= 0xffff or
        not is-valid-destination_ destination:
      return null
    best-prefix := -1
    next-hop/ByteArray? := null
    if is-on-link-unicast destination:
      best-prefix = prefix-length
      next-hop = destination
    routes.do: | route/Ipv4Route |
      if route.prefix-length > best-prefix and route.matches destination:
        best-prefix = route.prefix-length
        next-hop = route.next-hop
    if next-hop: return Ipv4RouteSelection address next-hop mtu
    if gateways.is-empty: return null
    return Ipv4RouteSelection address gateways[0] mtu

  is-valid-destination_ candidate/ByteArray -> bool:
    if not valid-unicast-ipv4-address candidate or candidate[0] == 127:
      return false
    candidate-key := ipv4-key candidate
    local-key := ipv4-key address
    if candidate-key == local-key: return false
    if prefix-length > 30: return true
    host-bits := 32 - prefix-length
    host-mask := (1 << host-bits) - 1
    network-mask := -1 << host-bits
    if (candidate-key & network-mask) != (local-key & network-mask): return true
    host := candidate-key & host-mask
    return host != 0 and host != host-mask

/** Static startup configuration for one Ethernet/IPv4 interface. */
class InterfaceConfig:
  hardware-address/ByteArray
  ipv4-address/ByteArray
  ttl/int
  prefix-length/int
  mtu/int
  gateways/List
  dns-servers/List
  routes/List

  constructor hardware-address/ByteArray ipv4-address/ByteArray
      --.ttl=64
      --.prefix-length=24
      --.mtu=1500
      --gateways/List=[]
      --dns-servers/List=[]
      --routes/List=[]:
    validate-link-configuration_ hardware-address ttl mtu
    ipv4 := Ipv4Configuration
        ipv4-address
        prefix-length
        --gateways=gateways
        --dns-servers=dns-servers
        --routes=routes
    this.hardware-address = copy-bytes_ hardware-address
    this.ipv4-address = copy-bytes_ ipv4.address
    this.gateways = copy-addresses_ ipv4.gateways
    this.dns-servers = copy-addresses_ ipv4.dns-servers
    this.routes = copy-routes_ ipv4.routes

  /** Returns this startup configuration's IPv4 portion. */
  ipv4-configuration -> Ipv4Configuration:
    return Ipv4Configuration
        ipv4-address
        prefix-length
        --gateways=gateways
        --dns-servers=dns-servers
        --routes=routes

  /** Returns whether $address is an on-link unicast peer address. */
  is-on-link-unicast address/ByteArray -> bool:
    return ipv4-configuration.is-on-link-unicast address

  /** Returns whether $address can be accepted as an IPv4 packet source. */
  is-valid-source address/ByteArray -> bool:
    return ipv4-configuration.is-valid-source address

validate-link-configuration_ hardware-address/ByteArray ttl/int mtu/int -> none:
  if not valid-unicast-hardware-address hardware-address or
      not 0 < ttl <= 255 or not 68 <= mtu <= 0xffff:
    throw "INVALID_ARGUMENT"

/** Returns whether $address is a usable unicast Ethernet address. */
valid-unicast-hardware-address address/ByteArray -> bool:
  if address.size != 6 or (address[0] & 1) != 0: return false
  any := false
  address.do: any = any or it != 0
  return any

/** Returns whether $address is a broadly usable unicast IPv4 address. */
valid-unicast-ipv4-address address/ByteArray -> bool:
  if address.size != 4: return false
  if address[0] == 0 or address[0] >= 224: return false
  return true

/** Converts a four-byte IPv4 address to its unsigned network-order key. */
ipv4-key address/ByteArray -> int:
  if address.size != 4: throw "INVALID_ARGUMENT"
  return io.BIG-ENDIAN.uint32 address 0

copy-addresses_ addresses/List -> List:
  result := []
  addresses.do: | address |
    if address is not ByteArray or address.size != 4: throw "INVALID_ARGUMENT"
    result.add (copy-bytes_ address)
  return result

copy-routes_ routes/List -> List:
  result := []
  routes.do: | route |
    if route is not Ipv4Route: throw "INVALID_ARGUMENT"
    result.add route.copy
  return result

copy-bytes_ bytes/ByteArray -> ByteArray:
  result := ByteArray bytes.size
  result.replace 0 bytes
  return result

bytes-equal_ first/ByteArray second/ByteArray -> bool:
  if first.size != second.size: return false
  first.size.repeat: | index |
    if first[index] != second[index]: return false
  return true
