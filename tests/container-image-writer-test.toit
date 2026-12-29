// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

// Tests that writing a container image can't damage the rest of the flash.

import expect show *
import system
import system.containers
import system.storage

PAGE-SIZE ::= 4096
CHUNK-SIZE ::= (system.BITS-PER-WORD + 1) * system.BYTES-PER-WORD
// Each chunk has one word that isn't written to the flash.
CHUNKS-PER-PAGE ::= PAGE-SIZE / (CHUNK-SIZE - system.BYTES-PER-WORD)

main:
  test-write-too-much
  test-bad-program-size
  test-bad-sizes

test-write-too-much:
  writer := containers.ContainerImageWriter PAGE-SIZE
  // The flash is almost empty, so the region follows the image.
  region := storage.Region.open --flash "after-image" --capacity=1000
  region.write --at=0 #[1, 2, 3, 4]
  chunk := ByteArray CHUNK-SIZE
  CHUNKS-PER-PAGE.repeat: writer.write chunk
  expect-throw "OUT_OF_BOUNDS": writer.write chunk
  expect-throw "OUT_OF_BOUNDS": writer.write (ByteArray 10)
  2.repeat: catch: writer.write chunk
  writer.close
  expect-equals #[1, 2, 3, 4] (region.read --from=0 --to=4)
  region.close
  regions := storage.Region.list --flash
  expect-equals ["flash:after-image"] regions

  // Partial-chunk overflow must not leave partial-chunk-fill_ stuck.
  writer2 := containers.ContainerImageWriter PAGE-SIZE
  (CHUNKS-PER-PAGE - 1).repeat: writer2.write chunk
  writer2.write chunk[..10]
  expect-throw "OUT_OF_BOUNDS": writer2.write chunk
  // The remaining bytes of the last chunk still fit cleanly.
  writer2.write chunk[10..]
  expect-throw "OUT_OF_BOUNDS": writer2.write #[1]
  writer2.close

/** The program size in the header of the image is zero or larger than the image. */
test-bad-program-size:
  [0x00, 0x7f, 0xff].do: | value/int |
    writer := containers.ContainerImageWriter PAGE-SIZE
    chunk := ByteArray CHUNK-SIZE --initial=value
    // The first word has the relocation bits.
    system.BYTES-PER-WORD.repeat: chunk[it] = 0
    CHUNKS-PER-PAGE.repeat: writer.write chunk
    expect-throw "OUT_OF_BOUNDS": writer.commit

test-bad-sizes:
  [0, -1, -5000, -100_000, int.MIN].do: | size/int |
    expect-throw "INVALID_ARGUMENT": containers.ContainerImageWriter size
  [int.MAX, int.MAX - PAGE-SIZE, int.MAX - PAGE-SIZE + 1].do: | capacity/int |
    expect-throw "INVALID_ARGUMENT":
      storage.Region.open --flash "huge" --capacity=capacity
  // The flash is still intact.
  region := storage.Region.open --flash "after-image" --capacity=1000
  expect-equals #[1, 2, 3, 4] (region.read --from=0 --to=4)
  region.close
