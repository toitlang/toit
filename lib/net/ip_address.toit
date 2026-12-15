// Copyright (C) 2020 Toitware ApS. All rights reserved.
// Use of this source code is governed by an MIT-style license that can be
// found in the lib/LICENSE file.

class IpAddress:
  raw ::= ?

  constructor .raw:
    if raw.size != 4 and raw.size != 16:
      throw "BAD_FORMAT"

  constructor.deserialize bytes/ByteArray:
    return IpAddress bytes

  constructor.parse ip:
    if ip.contains ":":
      bytes := parse-ipv6_ ip
      if not bytes: throw "BAD_FORMAT"
      raw = bytes
    else:
      raw = ByteArray 4
      i := 0
      ip.split ".":
        if i >= 4: throw "BAD_FORMAT"
        val := int.parse it
        if not 0 <= val <= 255: throw "BAD_FORMAT"
        raw[i] = val
        i++
      if i != 4: throw "BAD_FORMAT"

  is-ipv6 -> bool: return raw.size == 16

  operator == other:
    other-raw := other.raw
    if other-raw.size != raw.size: return false
    raw.size.repeat:
      if other-raw[it] != raw[it]: return false
    return true

  hash-code:
    code := 0
    raw.size.repeat:
      code *= 11
      code += raw[it]
      code &= 0xfffff
    return code

  stringify:
    if raw.size == 4:
      buffer := ""
      4.repeat:
        if it != 0: buffer += "."
        buffer += raw[it].stringify
      return buffer

    if raw.size == 16:
      buffer := ""
      8.repeat:
        if it != 0: buffer += ":"
        field := raw[it*2] << 8 | raw[it*2 + 1]
        buffer += field.stringify 16
        // TODO: Consider using compressed format.
      return buffer

    return "<invalid-ip>"

  to-byte-array: return raw

  /**
  Checks a string to detect if it is a parseable IP address.
  IPv4 addresses are checked for decimal dot notation, eg. 192.168.0.1
  IPv6 addresses are checked for hexadecimal colon notation, eg. 2001:db8::1234:5678
  */
  static is-valid str/string --accept-ipv4/bool=true --accept-ipv6/bool=false -> bool:
    if accept-ipv4 and ipv4-string_ str: return true
    return accept-ipv6 and (parse-ipv6_ str) != null

  static ipv4-string_ str/string -> bool:
    dots := 0
    last-dot := -1
    str.size.repeat: | i |
      char := str[i]
      if char == '.':
        part := str[last-dot + 1..i]
        if not 1 <= part.size <= 3: return false
        if part.size != 1 and part[0] == '0': return false  // Leading zeros.
        if part.size == 3 and (int.parse part) > 255: return false  // Parts must be in byte range.
        last-dot = i
        dots++
      else:
        if not '0' <= char <= '9': return false
    if dots != 3: return false
    tail := str[last-dot + 1..]
    if not 1 <= tail.size <= 3 or (tail.size > 1 and tail[0] == '0'): return false
    return (int.parse tail) <= 255

  static parse-ipv6_ str/string -> ByteArray?:
    // At most six hexadecimal groups and a dotted IPv4 tail, or eight groups.
    if not 2 <= str.size <= 45: return null
    last-colon := str.index-of --last ":"
    if last-colon < 0: return null
    address := ByteArray 16
    hex-end := address.size
    tail := str[last-colon + 1..]
    if tail.contains ".":
      if not (write-embedded-ipv4_ tail address): return null
      hex-end -= 4
      // Keep the second colon if compression immediately precedes the tail.
      if last-colon > 0 and str[last-colon - 1] == ':': last-colon++
      str = str[..last-colon]

    parts := str.split --at-first "::"
    prefix/string := parts.first
    if parts.size == 1:
      groups := prefix.split ":"
      if 2 * groups.size != hex-end: return null
      if not (write-ipv6-groups_ groups address 0): return null
      return address

    suffix/string := parts.last
    left := prefix == "" ? [] : prefix.split ":"
    right := suffix == "" ? [] : suffix.split ":"
    right-bytes := 2 * right.size
    if 2 * left.size + right-bytes >= hex-end: return null
    if not (write-ipv6-groups_ left address 0): return null
    if not (write-ipv6-groups_ right address (hex-end - right-bytes)): return null
    return address

  static write-ipv6-groups_ groups/List address/ByteArray at/int -> bool:
    groups.do: | group/string |
      if not 1 <= group.size <= 4: return false
      value := 0
      group.do: | char |
        digit := hex-char-to-value char --if-error=(: return false)
        value = (value << 4) | digit
      address[at] = value >> 8
      address[at + 1] = value & 0xff
      at += 2
    return true

  static write-embedded-ipv4_ tail/string address/ByteArray -> bool:
    octets := tail.split "."
    if octets.size != 4: return false
    at := address.size - 4
    octets.do: | octet/string |
      if not 1 <= octet.size <= 3: return false
      if octet.size > 1 and octet[0] == '0': return false
      value := 0
      octet.do: | char |
        if not '0' <= char <= '9': return false
        value = 10 * value + char - '0'
      if value > 255: return false
      address[at++] = value
    return true
