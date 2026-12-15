// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by an MIT-style license that can be
// found in the lib/LICENSE file.

import crypto.siphash show siphash

/** Computes the clocked tuple PRF from RFC 9293 section 3.4.1 and RFC 6528. */
initial-sequence key/ByteArray local-address/ByteArray local-port/int
    remote-address/ByteArray remote-port/int now-us/int -> int:
  if key.size != 16 or local-address.size != 4 or remote-address.size != 4 or
      not 0 < local-port <= 0xffff or
      not 0 < remote-port <= 0xffff or now-us < 0:
    throw "INVALID_ARGUMENT"
  tuple := ByteArray 12
  4.repeat: | index |
    tuple[index] = local-address[index]
    tuple[index + 6] = remote-address[index]
  tuple[4] = local-port >> 8
  tuple[5] = local-port
  tuple[10] = remote-port >> 8
  tuple[11] = remote-port
  digest := siphash tuple key --output-length=8
  keyed := digest[0] << 24 | digest[1] << 16 | digest[2] << 8 | digest[3]
  // RFC 6528's clock component advances approximately once every 4 us.
  clock := (now-us / 4) & 0xffff_ffff
  return (keyed + clock) & 0xffff_ffff
