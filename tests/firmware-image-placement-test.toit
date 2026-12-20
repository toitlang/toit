// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import io show LITTLE-ENDIAN
import uuid show Uuid

import ..tools.firmware as firmware

/**
Tests where the firmware tool places the container images in the DROM
  extension of an ESP32 binary.
*/

CHIP-ID-ESP32 ::= 0x00
CHIP-ID-ESP32-C6 ::= 0x0d

main:
  test-gap
  test-placement --chip-id=CHIP-ID-ESP32 --drom-address=0x3f400020
  test-placement --chip-id=CHIP-ID-ESP32-C6 --drom-address=0x42000020

test-gap:
  expect-equals 0 (firmware.image-cache-gap 0x3f404000 --way-size=0x4000 --offset=0)
  expect-equals 0x3ffc (firmware.image-cache-gap 0x3f404004 --way-size=0x4000 --offset=0)
  expect-equals 0x1000 (firmware.image-cache-gap 0x3f404000 --way-size=0x4000 --offset=0x1000)
  expect-equals 0x3ff0 (firmware.image-cache-gap 0x3f405010 --way-size=0x4000 --offset=0x1000)
  expect-equals 0 (firmware.image-cache-gap 0x3f409234 --way-size=0x4000 --offset=0x1234)

/**
A container whose relocated image is $size_ bytes of $fill_.
*/
class FakeContainer extends firmware.ContainerEntry:
  size_/int
  fill_/int

  constructor name/string .size_ .fill_:
    super Uuid.NIL name #[] --flags=0 --assets=null --word-size=4

  relocated-size -> int:
    return size_

  relocate --relocation-base/int --attach-assets/bool --system-uuid/Uuid -> ByteArray:
    return ByteArray size_ --initial=fill_

/**
An ESP32 binary with one DROM segment of $size bytes at $address that holds
  the image-details area the firmware tool patches.
*/
make-binary --chip-id/int --address/int --size/int -> ByteArray:
  header := ByteArray 24
  header[0] = 0xe9  // Magic.
  header[1] = 1     // Segment count.
  header[12] = chip-id
  segment-header := ByteArray 8
  LITTLE-ENDIAN.put-uint32 segment-header 0 address
  LITTLE-ENDIAN.put-uint32 segment-header 4 size
  data := ByteArray size
  // The image-details area: two magic words around a word and a uuid.
  LITTLE-ENDIAN.put-uint32 data 64 0x7017da7a
  LITTLE-ENDIAN.put-uint32 data (64 + 4 + 4 + Uuid.SIZE) 0x00c09f19
  // The checksum byte; the tool recomputes it.
  return header + segment-header + data + (ByteArray 16)

test-placement --chip-id/int --drom-address/int:
  // Odd sizes, so that images would land anywhere without placement.
  input := make-binary --chip-id=chip-id --address=drom-address --size=0x2344
  containers := [
    FakeContainer "system" 0x6a14 0x11,
    FakeContainer "first" 0x4e28 0x22,
    FakeContainer "second" 0x0c4c 0x33,
  ]
  output := firmware.extract-binary-content
      --binary-input=input
      --containers=containers
      --system-uuid=Uuid.NIL
      --config-encoded=#[1, 2, 3]

  binary := firmware.Esp32Binary output
  way-size := binary.image-cache-way-size
  way-offset := binary.image-cache-way-offset
  if chip-id == CHIP-ID-ESP32:
    expect-equals 16 * 1024 way-size
  else:
    expect-equals 0 way-size

  drom-start := 24 + 8
  drom-size := LITTLE-ENDIAN.uint32 output 24 + 4
  drom := output[drom-start..drom-start + drom-size]
  extension := 0x2344
  expect-equals 0x98dfc301 (LITTLE-ENDIAN.uint32 drom extension)
  used := LITTLE-ENDIAN.uint32 drom extension + 4
  expect-equals containers.size (LITTLE-ENDIAN.uint32 drom extension + 12)
  // The config follows the used part.
  expect-equals 3 (LITTLE-ENDIAN.uint32 drom extension + used)
  expect-equals #[1, 2, 3] drom[extension + used + 4..extension + used + 7]

  previous-end := drom-address + extension + 5 * 4 + 8 * containers.size
  containers.size.repeat: | index/int |
    container/FakeContainer := containers[index]
    address := LITTLE-ENDIAN.uint32 drom extension + 5 * 4 + index * 8
    size := LITTLE-ENDIAN.uint32 drom extension + 5 * 4 + index * 8 + 4
    expect-equals container.size_ size
    if way-size == 0:
      expect-equals previous-end address
    else:
      expect-equals way-offset (address & (way-size - 1))
      expect previous-end <= address < previous-end + way-size
    offset := address - drom-address
    expect-equals #[container.fill_] drom[offset..offset + 1]
    expect-equals #[container.fill_] drom[offset + size - 1..offset + size]
    previous-end = address + size
  expect previous-end <= drom-address + extension + used
