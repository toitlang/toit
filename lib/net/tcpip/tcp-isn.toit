// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by an MIT-style license that can be
// found in the lib/LICENSE file.

import crypto.siphash show siphash
import io show BIG-ENDIAN

/** Computes the clocked IPv4 or IPv6 tuple PRF from RFC 9293 and RFC 6528. */
initial-sequence key/ByteArray local-address/ByteArray local-port/int
    remote-address/ByteArray remote-port/int now-us/int -> int:
  address-size := local-address.size
  if key.size != 16 or address-size != remote-address.size or
      (address-size != 4 and address-size != 16) or
      not 0 < local-port <= 0xffff or
      not 0 < remote-port <= 0xffff or now-us < 0:
    throw "INVALID_ARGUMENT"
  remote-offset := address-size + 2
  tuple := ByteArray (2 * remote-offset)
  tuple.replace 0 local-address
  BIG-ENDIAN.put-uint16 tuple address-size local-port
  tuple.replace remote-offset remote-address
  BIG-ENDIAN.put-uint16 tuple (remote-offset + address-size) remote-port
  digest := siphash tuple key --output-length=8
  keyed := digest[0] << 24 | digest[1] << 16 | digest[2] << 8 | digest[3]
  // RFC 6528's clock component advances approximately once every 4 us.
  clock := (now-us / 4) & 0xffff_ffff
  return (keyed + clock) & 0xffff_ffff
