// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by the LGPL-2.1 license in LICENSE.

import io
import io show LITTLE-ENDIAN ByteOrder

abstract class RelocatedOutput:
  static ENDIAN/ByteOrder ::= LITTLE-ENDIAN

  out-le/io.EndianWriter
  word-size/int

  constructor out/io.Writer --.word-size:
    out-le = out.little-endian

  abstract write-start -> none
  abstract write-word word/int is-relocatable/bool -> none
  abstract write-end -> none

  write relocatable/ByteArray -> none:
    chunk-size := (word-size * 8 + 1) * word-size
    write-start
    List.chunk-up 0 relocatable.size chunk-size: | from to |
      write-chunk relocatable[from..to]
    write-end

  write-chunk chunk/ByteArray -> none:
    if word-size == 4:
      mask := ENDIAN.uint32 chunk 0
      for pos := word-size; pos < chunk.size; pos += word-size:
        word := ENDIAN.uint32 chunk pos
        write-word word ((mask & 1) != 0)
        mask = mask >> 1
    else if word-size == 8:
      mask := ENDIAN.int64 chunk 0
      for pos := word-size; pos < chunk.size; pos += word-size:
        word := ENDIAN.int64 chunk pos
        write-word word ((mask & 1) != 0)
        mask = mask >> 1
    else:
      unreachable

class BinaryRelocatedOutput extends RelocatedOutput:
  relocation-base/int ::= ?

  constructor out/io.Writer .relocation-base --word-size/int:
    super out --word-size=word-size

  write-start -> none:
    // Nothing to add here.

  write-end -> none:
    // Nothing to add here.

  write-word word/int is-relocatable/bool -> none:
    if is-relocatable: word += relocation-base
    if word-size == 4:
      out-le.write-uint32 word
    else:
      out-le.write-int64 word
