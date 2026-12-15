// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by an MIT-style license that can be
// found in the lib/LICENSE file.

import io

/**
Checked, non-owning views over packet bytes.

Wire parsers retain the original byte array and pass offsets between layers.
They return null for truncated input instead of relying on an out-of-bounds
exception.
*/

class PacketView:
  data_/ByteArray
  from_/int
  to_/int

  /** Constructs a view over $data from $from, inclusive, to $to, exclusive. */
  constructor data/ByteArray --from/int=0 --to/int=data.size:
    if not 0 <= from <= to <= data.size: throw "OUT_OF_BOUNDS"
    data_ = data
    from_ = from
    to_ = to

  /** Returns the number of bytes in this view. */
  size -> int: return to_ - from_

  /** Returns the byte at $offset, or null when it is outside this view. */
  byte-at offset/int -> int?:
    if not 0 <= offset < size: return null
    return data_[from_ + offset]

  /** Returns the big-endian 16-bit value at $offset, or null if truncated. */
  uint16 offset/int -> int?:
    if not 0 <= offset <= size - 2: return null
    return data_[from_ + offset] << 8 | data_[from_ + offset + 1]

  /** Returns the big-endian 32-bit value at $offset, or null if truncated. */
  uint32 offset/int -> int?:
    if not 0 <= offset <= size - 4: return null
    return io.BIG-ENDIAN.uint32 data_ (from_ + offset)

  /** Returns a nested view, or null when its bounds are invalid. */
  subview from/int --to/int=size -> PacketView?:
    if not 0 <= from <= to <= size: return null
    return PacketView data_ --from=(from_ + from) --to=(from_ + to)

  /**
  Copies the range from $from, inclusive, to $to, exclusive, into $target at
    $at.
  */
  copy-to target/ByteArray --at/int=0 --from/int=0 --to/int=size -> none:
    if not 0 <= from <= to <= size: throw "OUT_OF_BOUNDS"
    target.replace at data_ (from_ + from) (from_ + to)

  /** Returns an owned copy of the viewed bytes. */
  copy -> ByteArray:
    result := ByteArray size
    copy-to result
    return result

  /** Returns whether this view has the same bytes as $other. */
  equals-bytes other/ByteArray -> bool:
    if size != other.size: return false
    size.repeat: | index |
      if data_[from_ + index] != other[index]: return false
    return true

class PacketCursor:
  view_/PacketView
  offset_/int := 0

  /** Constructs a cursor at the beginning of the supplied view. */
  constructor .view_:

  /** Returns the number of unread bytes. */
  remaining -> int: return view_.size - offset_

  /** Returns the current offset in the view. */
  offset -> int: return offset_

  /** Reads one byte, or returns null without advancing when truncated. */
  read-uint8 -> int?:
    value := view_.byte-at offset_
    if not value: return null
    offset_++
    return value

  /** Reads a big-endian 16-bit value, or returns null when truncated. */
  read-uint16 -> int?:
    value := view_.uint16 offset_
    if not value: return null
    offset_ += 2
    return value

  /** Takes a view of $count bytes, or returns null when truncated. */
  take count/int -> PacketView?:
    if not 0 <= count <= remaining: return null
    result := view_.subview offset_ --to=(offset_ + count)
    offset_ += count
    return result
