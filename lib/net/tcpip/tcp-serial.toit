// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by an MIT-style license that can be
// found in the lib/LICENSE file.

MASK ::= 0xffff_ffff
HALF-RANGE_ ::= 0x8000_0000

/** Returns $value reduced to one TCP 32-bit sequence number. */
sequence value/int -> int: return value & MASK

/** Adds $delta modulo 2^32. */
add value/int delta/int -> int: return (value + delta) & MASK

/** Returns the forward modulo-2^32 distance from $first to $second. */
distance first/int second/int -> int: return (second - first) & MASK

/** RFC serial comparison, valid when the compared distance is below 2^31. */
less first/int second/int -> bool:
  delta := distance first second
  return delta != 0 and delta < HALF-RANGE_

/** RFC serial less-than-or-equal comparison. */
less-equal first/int second/int -> bool:
  return first == second or less first second

/** Returns whether $value is in the inclusive serial interval [$first,$last]. */
in-closed-range value/int first/int last/int -> bool:
  return less-equal first value and less-equal value last

/** Returns whether $value is in the half-open serial interval [$first,$last). */
in-half-open-range value/int first/int last/int -> bool:
  return less-equal first value and less value last
