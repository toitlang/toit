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

  /**
  Parses the given $ip string.

  Supports IPv4 addresses in dotted decimal notation, like "192.168.0.1", and
    IPv6 addresses in hexadecimal colon notation, like "2001:db8::1234:5678".

  Throws "BAD_FORMAT" if the string isn't an IP address.
  */
  constructor.parse ip/string:
    raw = parse_ ip

  static parse_ str/string -> ByteArray:
    if result := parse-ipv4_ str --allow-leading-zeros: return result
    if result := parse-ipv6_ str: return result
    throw "BAD_FORMAT"

  is-ipv6 -> bool: return raw.size == 16

  operator == other:
    if other is not IpAddress: return false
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
    if accept-ipv4 and parse-ipv4_ str: return true
    return accept-ipv6 and (parse-ipv6_ str) != null

  /** Returns the 4 bytes of the address, or null if $str isn't an IPv4 address. */
  static parse-ipv4_ str/string --allow-leading-zeros/bool=false -> ByteArray?:
    result := ByteArray 4
    index := 0
    digits := 0
    value := 0
    str.size.repeat:
      char := str.at --raw it
      if char == '.':
        if digits == 0 or index == 3: return null
        result[index++] = value
        digits = 0
        value = 0
      else:
        if not '0' <= char <= '9': return null
        if digits > 0 and value == 0 and not allow-leading-zeros: return null
        digits++
        value = value * 10 + char - '0'
        if value > 255: return null
    if digits == 0 or index != 3: return null
    result[3] = value
    return result

  /** Returns the 16 bytes of the address, or null if $str isn't an IPv6 address. */
  static parse-ipv6_ str/string -> ByteArray?:
    result := ByteArray 16
    size := 0
    // The position in the result where "::" stands for one or more zero fields.
    gap := -1
    index := 0
    if str.starts-with "::":
      gap = 0
      index = 2
    while index < str.size:
      end := str.index-of ":" index --if-absent=: str.size
      if end == str.size and size <= 12:
        // The last 4 bytes can be written like an IPv4 address.
        if ipv4 := parse-ipv4_ str[index..]:
          result.replace size ipv4
          size += 4
          break
      if size == 16 or not 1 <= end - index <= 4: return null
      field := 0
      for i := index; i < end; i++:
        digit := hex-char-to-value (str.at --raw i) --if-error=(: return null)
        field = field << 4 | digit
      result[size++] = field >> 8
      result[size++] = field & 0xff
      if end == str.size: break
      index = end + 1
      if index == str.size: return null
      if (str.at --raw index) == ':':
        if gap >= 0: return null
        gap = size
        index++
    if gap < 0: return size == 16 ? result : null
    if size == 16: return null
    tail := result.copy gap size
    result.fill --from=gap 0
    result.replace (16 - tail.size) tail
    return result
