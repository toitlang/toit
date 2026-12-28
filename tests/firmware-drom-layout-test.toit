// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import bitmap
import crypto.sha256 as crypto
import expect show *
import io show LITTLE-ENDIAN
import uuid show Uuid

import ..tools.firmware as firmware

MMU-PAGE-SIZE ::= 0x10000
IMAGE-HEADER-SIZE ::= 24
SEGMENT-HEADER-SIZE ::= 8
MAGIC-1 ::= 0x7017da7a
MAGIC-2 ::= 0x00c09f19
EXTENSION-MARKER ::= 0x98dfc301
EXTENSION-CHECKSUM ::= 0xb3147ee9

TEST-UUID ::= Uuid.uuid5 "test" "firmware-drom-layout"

class SegmentSpec:
  address/int
  bits/ByteArray

  constructor .address .bits:

class ParsedSegment:
  address/int
  offset/int
  bits/ByteArray

  constructor .address .offset .bits:

  size -> int:
    return bits.size

  data-offset -> int:
    return offset + SEGMENT-HEADER-SIZE

  end -> int:
    return offset + SEGMENT-HEADER-SIZE + size

main:
  test-compact-non-page-multiple-extension
  test-all-chip-address-maps
  test-coincidentally-aligned-ram-segment
  test-discard-existing-padding-segments
  test-gap-0
  test-gap-4-and-gap-8-after-extended-drom
  test-gap-4-and-gap-8-not-after-extended-drom
  test-segment-splitting-and-padding
  test-max-segments-limit
  test-unaligned-extension-rejected

/**
Builds a raw ESP32 image binary from the given $segments.
*/
build-image -> ByteArray
    --chip-id/int=firmware.Esp32Binary.ESP-CHIP-ID-ESP32
    --segments/List
    --hash-appended/bool=true:
  header := ByteArray IMAGE-HEADER-SIZE
  header[0] = 0xe9
  header[1] = segments.size
  header[12] = chip-id
  header[23] = hash-appended ? 1 : 0

  end := IMAGE-HEADER-SIZE
  segments.do: | seg/SegmentSpec |
    end += SEGMENT-HEADER-SIZE + seg.bits.size

  xor-checksum-offset := ((end + 1 + 15) & ~15) - 1
  total-size := xor-checksum-offset + 1 + (hash-appended ? 32 : 0)
  result := ByteArray total-size
  result.replace 0 header

  xor-checksum := 0xef
  offset := IMAGE-HEADER-SIZE
  segments.do: | seg/SegmentSpec |
    LITTLE-ENDIAN.put-uint32 result offset seg.address
    LITTLE-ENDIAN.put-uint32 result (offset + 4) seg.bits.size
    result.replace (offset + SEGMENT-HEADER-SIZE) seg.bits
    acc := #[0]
    bitmap.blit seg.bits acc seg.bits.size
        --destination-pixel-stride=0
        --operation=bitmap.XOR
    xor-checksum ^= acc[0]
    offset += SEGMENT-HEADER-SIZE + seg.bits.size

  result[xor-checksum-offset] = xor-checksum
  if hash-appended:
    sha := crypto.sha256 result 0 (xor-checksum-offset + 1)
    result.replace (xor-checksum-offset + 1) sha
  return result

/**
Parses a serialized ESP32 image and validates its header, XOR checksum, and SHA256.
*/
parse-image bits/ByteArray -> List:
  expect-equals 0xe9 bits[0]
  count := bits[1]
  expect count <= 16
  hash-appended := bits[23] == 1

  segments := []
  offset := IMAGE-HEADER-SIZE
  xor-checksum := 0xef
  count.repeat:
    address := LITTLE-ENDIAN.uint32 bits offset
    size := LITTLE-ENDIAN.uint32 bits (offset + 4)
    expect-equals 0 (size & 3)
    data := bits[offset + SEGMENT-HEADER-SIZE..offset + SEGMENT-HEADER-SIZE + size]
    segments.add (ParsedSegment address offset data)
    acc := #[0]
    bitmap.blit data acc data.size
        --destination-pixel-stride=0
        --operation=bitmap.XOR
    xor-checksum ^= acc[0]
    offset += SEGMENT-HEADER-SIZE + size

  xor-checksum-offset := ((offset + 1 + 15) & ~15) - 1
  expect-equals xor-checksum bits[xor-checksum-offset]
  if hash-appended:
    expected-size := xor-checksum-offset + 1 + 32
    expect-equals expected-size bits.size
    expected-sha := crypto.sha256 bits 0 (xor-checksum-offset + 1)
    expect-bytes-equal expected-sha bits[xor-checksum-offset + 1..]
  else:
    expect-equals (xor-checksum-offset + 1) bits.size
  return segments

make-pattern size/int seed/int -> ByteArray:
  return ByteArray size: ((it * 31 + seed * 17 + 7) & 0xff)

make-drom-bits size/int --seed/int=1 -> ByteArray:
  expect size >= 64
  expect-equals 0 (size & 3)
  bits := make-pattern size seed
  // Place image details markers at offset 16.
  LITTLE-ENDIAN.put-uint32 bits 16 MAGIC-1
  // Clear details area (4-byte table address + 16-byte UUID).
  20.repeat: bits[20 + it] = 0
  LITTLE-ENDIAN.put-uint32 bits 40 MAGIC-2
  return bits

make-drom-extension used-size/int free-size/int --image-count/int=1 -> ByteArray:
  expect used-size >= 20
  expect-equals 0 (used-size & 3)
  expect-equals 0 (free-size & 3)
  extension := ByteArray (used-size + free-size)
  // Fill payload portion after 20-byte header with deterministic bytes.
  for i := 20; i < used-size; i++:
    extension[i] = (i * 13 + 5) & 0xff
  LITTLE-ENDIAN.put-uint32 extension 0 EXTENSION-MARKER
  LITTLE-ENDIAN.put-uint32 extension 4 used-size
  LITTLE-ENDIAN.put-uint32 extension 8 free-size
  LITTLE-ENDIAN.put-uint32 extension 12 image-count
  checksum := EXTENSION-CHECKSUM
  4.repeat: checksum ^= LITTLE-ENDIAN.uint32 extension (it * 4)
  LITTLE-ENDIAN.put-uint32 extension 16 checksum
  return extension

is-mapped address/int map/firmware.AddressMap -> bool:
  return (map.drom-map-start <= address < map.drom-map-end) or
      (map.irom-map-start <= address < map.irom-map-end)

/**
Merges adjacent RAM-loaded segments into canonical sorted ranges and verifies
  that no two RAM segments overlap.
*/
collect-ram-ranges segments/List map/firmware.AddressMap -> List:
  ram := []
  segments.do: | seg |
    if seg.address == 0 or (is-mapped seg.address map): continue.do
    ram.add (SegmentSpec seg.address seg.bits)
  ram.sort --in-place: | a/SegmentSpec b/SegmentSpec |
    a.address.compare-to b.address
  merged := []
  ram.do: | seg/SegmentSpec |
    if not merged.is-empty:
      last/SegmentSpec := merged.last
      last-end := last.address + last.bits.size
      expect last-end <= seg.address
      if last-end == seg.address:
        merged[merged.size - 1] = SegmentSpec last.address (last.bits + seg.bits)
        continue.do
    merged.add seg
  return merged

/**
Verifies all layout invariants on the parsed $segments.
*/
verify-layout
    segments/List
    map/firmware.AddressMap
    --expected-mapped/List
    --expected-ram/List -> none:
  expect segments.size <= 16
  // Trailing padding segments serve no purpose and must never be emitted.
  expect (segments.last.address != 0)

  actual-mapped := []
  segments.do: | seg/ParsedSegment |
    if is-mapped seg.address map:
      expect-equals (seg.address % MMU-PAGE-SIZE) (seg.data-offset % MMU-PAGE-SIZE)
      actual-mapped.add seg

  expect-equals expected-mapped.size actual-mapped.size
  expected-mapped.size.repeat: | i |
    expected/SegmentSpec := expected-mapped[i]
    actual/ParsedSegment := actual-mapped[i]
    expect-equals expected.address actual.address
    expect-bytes-equal expected.bits actual.bits

  actual-ram := collect-ram-ranges segments map
  expect-equals expected-ram.size actual-ram.size
  expected-ram.size.repeat: | i |
    expected/SegmentSpec := expected-ram[i]
    actual/SegmentSpec := actual-ram[i]
    expect-equals expected.address actual.address
    expect-bytes-equal expected.bits actual.bits

/**
Verifies that $parts partition [0, $total-size) contiguously without gaps or overlaps.
*/
verify-contiguous-parts parts/List total-size/int -> none:
  cursor := 0
  parts.do: | part/Map |
    expect-equals cursor part["from"]
    expect part["to"] >= part["from"]
    cursor = part["to"]
  expect-equals total-size cursor

test-compact-non-page-multiple-extension:
  map := firmware.Esp32AddressMap
  drom-addr := 0x3f400020
  irom-addr := 0x400d0020
  dram-addr := 0x3ffb0000
  iram-addr := 0x40080000

  drom-bits := make-drom-bits 0x4000 --seed=1
  irom-bits := make-pattern 0x3000 2
  // Enough RAM data to fill the gap between DROM and IROM.
  dram-bits := make-pattern 0x8000 3
  iram-bits := make-pattern 0xa000 4

  // Build an initial image with DROM at 0x20, RAM segments filling to next 64KB
  // page, then IROM aligned to 0x20.
  pad-before-irom := MMU-PAGE-SIZE - (drom-bits.size + SEGMENT-HEADER-SIZE) - (dram-bits.size + SEGMENT-HEADER-SIZE) - SEGMENT-HEADER-SIZE
  expect pad-before-irom > 0
  initial-segments := [
    SegmentSpec drom-addr drom-bits,
    SegmentSpec dram-addr dram-bits,
    SegmentSpec iram-addr iram-bits[..pad-before-irom],
    SegmentSpec irom-addr irom-bits,
    SegmentSpec (iram-addr + pad-before-irom) iram-bits[pad-before-irom..],
  ]
  initial-raw := build-image --segments=initial-segments
  binary := firmware.Esp32Binary initial-raw

  // Extend DROM by a non-64KB-multiple size (4-byte aligned): 0x1234 bytes.
  extension := make-drom-extension 0x1000 0x234
  table-addr := binary.extend-drom-address
  expect-equals (drom-addr + drom-bits.size) table-addr
  binary.patch-extend-drom TEST-UUID table-addr extension

  out-bits := binary.bits
  out-segments := parse-image out-bits

  // Image must grow by roughly extension.size, nowhere near a 64 KiB step!
  growth := out-bits.size - initial-raw.size
  expect growth < extension.size + 64
  expect growth >= extension.size - 64

  expected-drom := drom-bits.copy
  firmware.patch-details-esp32 expected-drom TEST-UUID table-addr
  expected-drom += extension

  verify-layout out-segments map
      --expected-mapped=[
        SegmentSpec drom-addr expected-drom,
        SegmentSpec irom-addr irom-bits,
      ]
      --expected-ram=(collect-ram-ranges initial-segments map)

  verify-contiguous-parts (binary.parts out-bits) out-bits.size

test-all-chip-address-maps:
  configs := [
    // [chip-id, address-map, drom-addr, irom-addr, dram-addr, iram-addr]
    [firmware.Esp32Binary.ESP-CHIP-ID-ESP32,    firmware.Esp32AddressMap,   0x3f400020, 0x400d0020, 0x3ffb0000, 0x40080000],
    [firmware.Esp32Binary.ESP-CHIP-ID-ESP32-C3, firmware.Esp32C3AddressMap, 0x3c000020, 0x42000020, 0x3fc80000, 0x40380000],
    [firmware.Esp32Binary.ESP-CHIP-ID-ESP32-C6, firmware.Esp32C6AddressMap, 0x42000020, 0x42020020, 0x40800000, 0x40810000],
    [firmware.Esp32Binary.ESP-CHIP-ID-ESP32-P4, firmware.Esp32P4AddressMap, 0x40000020, 0x40020020, 0x4ff00000, 0x4ff10000],
    [firmware.Esp32Binary.ESP-CHIP-ID-ESP32-S2, firmware.Esp32S2AddressMap, 0x3f000020, 0x40080020, 0x3ffb0000, 0x40020000],
    [firmware.Esp32Binary.ESP-CHIP-ID-ESP32-S3, firmware.Esp32S3AddressMap, 0x3c000020, 0x42000020, 0x3fc90000, 0x40378000],
  ]

  configs.do: | cfg/List |
    chip-id/int := cfg[0]
    map/firmware.AddressMap := cfg[1]
    drom-addr/int := cfg[2]
    irom-addr/int := cfg[3]
    dram-addr/int := cfg[4]
    iram-addr/int := cfg[5]

    // On chips where DROM and IROM share the same range (C6, P4),
    // find-last-drom-segment_ picks the highest address in DROM range,
    // so put IROM first and DROM second (or check both orders where distinct).
    first-mapped-addr := drom-addr
    second-mapped-addr := irom-addr
    first-bits := make-drom-bits 0x2000 --seed=11
    second-bits := make-pattern 0x2000 12
    if map.drom-map-start == map.irom-map-start:
      // Put the image details in the higher-addressed segment since
      // find-last-drom-segment_ selects the highest DROM-range segment.
      first-bits = make-pattern 0x2000 12
      second-bits = make-drom-bits 0x2000 --seed=11

    dram-bits := make-pattern 0x9000 13
    iram-bits := make-pattern 0x9000 14

    // Align second mapped segment at next 64KB page + 0x20.
    // First mapped segment starts at data_offset 0x20, size 0x2000 -> ends at 0x2020.
    // Gap to 0x10020 is 0xdfe0. Put dram (0x9000 + 8 = 0x9008) + part of iram.
    gap := MMU-PAGE-SIZE - (first-bits.size + SEGMENT-HEADER-SIZE)
    iram-part1 := gap - (dram-bits.size + SEGMENT-HEADER-SIZE) - SEGMENT-HEADER-SIZE
    initial-segments := [
      SegmentSpec first-mapped-addr first-bits,
      SegmentSpec dram-addr dram-bits,
      SegmentSpec iram-addr iram-bits[..iram-part1],
      SegmentSpec second-mapped-addr second-bits,
      SegmentSpec (iram-addr + iram-part1) iram-bits[iram-part1..],
    ]
    raw := build-image --chip-id=chip-id --segments=initial-segments
    binary := firmware.Esp32Binary raw
    extension := make-drom-extension 0x800 0x414
    table-addr := binary.extend-drom-address
    binary.patch-extend-drom TEST-UUID table-addr extension

    out-bits := binary.bits
    out-segments := parse-image out-bits

    expected-first := first-bits
    expected-second := second-bits
    if map.drom-map-start == map.irom-map-start:
      expected-second = second-bits.copy
      firmware.patch-details-esp32 expected-second TEST-UUID table-addr
      expected-second += extension
    else:
      expected-first = first-bits.copy
      firmware.patch-details-esp32 expected-first TEST-UUID table-addr
      expected-first += extension

    verify-layout out-segments map
        --expected-mapped=[
          SegmentSpec first-mapped-addr expected-first,
          SegmentSpec second-mapped-addr expected-second,
        ]
        --expected-ram=(collect-ram-ranges initial-segments map)

test-coincidentally-aligned-ram-segment:
  // Regression test for the old is-page-aligned_ modulo coincidence bug:
  // Place a RAM segment whose original data_offset % 64KB == load_address % 64KB.
  // It MUST still be treated as RAM-loaded (movable), NOT flash-mapped.
  map := firmware.Esp32AddressMap
  drom-addr := 0x3f400020
  irom-addr := 0x400d0020

  drom-bits := make-drom-bits 0x2000 --seed=21
  // DROM ends at file offset 24 + 8 + 0x2000 = 0x2020.
  // Next segment's data_offset is 0x2020 + 8 = 0x2028!
  // Give the DRAM segment load address 0x3ffb2028 so data_offset % 64KB == addr % 64KB!
  coincidental-dram-addr := 0x3ffb2028
  coincidental-dram-bits := make-pattern 0x4000 22
  other-iram-addr := 0x40080000
  // Fill the rest of the page up to IROM at 0x10020.
  remaining-gap := MMU-PAGE-SIZE - (drom-bits.size + SEGMENT-HEADER-SIZE) - (coincidental-dram-bits.size + SEGMENT-HEADER-SIZE)
  other-iram-part1-size := remaining-gap - SEGMENT-HEADER-SIZE
  other-iram-bits := make-pattern (other-iram-part1-size + 0x2000) 23
  irom-bits := make-pattern 0x1000 24

  initial-segments := [
    SegmentSpec drom-addr drom-bits,
    SegmentSpec coincidental-dram-addr coincidental-dram-bits,
    SegmentSpec other-iram-addr other-iram-bits[..other-iram-part1-size],
    SegmentSpec irom-addr irom-bits,
    SegmentSpec (other-iram-addr + other-iram-part1-size) other-iram-bits[other-iram-part1-size..],
  ]
  initial-raw := build-image --segments=initial-segments

  // Confirm the precondition: the DRAM segment IS coincidentally page-aligned in the input.
  parsed-in := parse-image initial-raw
  expect-equals (coincidental-dram-addr % MMU-PAGE-SIZE) (parsed-in[1].data-offset % MMU-PAGE-SIZE)

  binary := firmware.Esp32Binary initial-raw
  // Extend DROM by 0x1000 bytes. If the coincidental DRAM segment were misclassified
  // as fixed/flash-mapped, it would force a full 64 KiB padding gap before it!
  extension := make-drom-extension 0xc00 0x400
  table-addr := binary.extend-drom-address
  binary.patch-extend-drom TEST-UUID table-addr extension

  out-bits := binary.bits
  out-segments := parse-image out-bits

  // Must NOT have grown by ~64 KiB!
  expect (out-bits.size - initial-raw.size) < extension.size + 64

  // Verify the coincidental DRAM segment actually moved (no longer stuck at 0x2028 mod 64KB).
  dram-seg := null
  out-segments.do: | seg/ParsedSegment |
    if seg.address == coincidental-dram-addr: dram-seg = seg
  expect-not-null dram-seg
  expect (dram-seg.data-offset % MMU-PAGE-SIZE != coincidental-dram-addr % MMU-PAGE-SIZE)

  expected-drom := drom-bits.copy
  firmware.patch-details-esp32 expected-drom TEST-UUID table-addr
  expected-drom += extension

  verify-layout out-segments map
      --expected-mapped=[
        SegmentSpec drom-addr expected-drom,
        SegmentSpec irom-addr irom-bits,
      ]
      --expected-ram=(collect-ram-ranges initial-segments map)

test-discard-existing-padding-segments:
  // Regression test: pre-existing address == 0 padding segments must be dropped
  // before re-packing, never carried into pending or emitted at the end.
  map := firmware.Esp32AddressMap
  drom-addr := 0x3f400020
  irom-addr := 0x400d0020
  dram-addr := 0x3ffb0000

  drom-bits := make-drom-bits 0x2000 --seed=31
  irom-bits := make-pattern 0x1000 32
  // Total RAM data is 0x4000, split in half with an address==0 padding segment between!
  // Input layout:
  //   seg 0: DROM at 0x20, size 0x2000 (end 0x2020)
  //   seg 1: DRAM part 1 (0x2000 bytes, end 0x4028)
  //   seg 2: padding (address 0) filling up to 0x10018 (so IROM data is at 0x10020)
  //   seg 3: IROM at 0x10020, size 0x1000
  //   seg 4: DRAM part 2 (0x2000 bytes) — adjacent in RAM to DRAM part 1!
  dram-full := make-pattern 0x4000 33
  dram-part1 := dram-full[..0x2000]
  dram-part2 := dram-full[0x2000..]
  pad-size := MMU-PAGE-SIZE - (drom-bits.size + SEGMENT-HEADER-SIZE) - (dram-part1.size + SEGMENT-HEADER-SIZE) - SEGMENT-HEADER-SIZE
  expect pad-size > 0

  initial-segments := [
    SegmentSpec drom-addr drom-bits,
    SegmentSpec dram-addr dram-part1,
    SegmentSpec 0 (ByteArray pad-size),
    SegmentSpec irom-addr irom-bits,
    SegmentSpec (dram-addr + dram-part1.size) dram-part2,
  ]
  initial-raw := build-image --segments=initial-segments
  binary := firmware.Esp32Binary initial-raw

  // Extend DROM so that the new gap before IROM is EXACTLY filled by the merged
  // 0x4000-byte DRAM segment (no padding segment needed at all!).
  // Target: DROM_size_after + 8 + DRAM_full.size + 8 == 0x10000
  // => DROM_size_after = 0x10000 - 0x4000 - 16 = 0xbff0
  // => extension size = 0xbff0 - 0x2000 = 0x9ff0
  extension := make-drom-extension 0x9000 0xff0
  table-addr := binary.extend-drom-address
  binary.patch-extend-drom TEST-UUID table-addr extension

  out-bits := binary.bits
  out-segments := parse-image out-bits

  // Must have ZERO address == 0 padding segments anywhere!
  out-segments.do: | seg/ParsedSegment |
    expect (seg.address != 0)

  // Should be exactly 3 segments: [DROM, merged DRAM, IROM]!
  expect-equals 3 out-segments.size
  expect-equals drom-addr out-segments[0].address
  expect-equals dram-addr out-segments[1].address
  expect-equals dram-full.size out-segments[1].size
  expect-equals irom-addr out-segments[2].address

  expected-drom := drom-bits.copy
  firmware.patch-details-esp32 expected-drom TEST-UUID table-addr
  expected-drom += extension

  verify-layout out-segments map
      --expected-mapped=[
        SegmentSpec drom-addr expected-drom,
        SegmentSpec irom-addr irom-bits,
      ]
      --expected-ram=(collect-ram-ranges initial-segments map)

test-gap-0:
  map := firmware.Esp32AddressMap
  drom-addr := 0x3f400020
  // Choose irom-addr so that after extending DROM, gap == 0 right after DROM!
  drom-bits := make-drom-bits 0x1000 --seed=41
  extension := make-drom-extension 0x800 0x400  // 0xc00 bytes.
  // Extended DROM size = 0x1c00.
  // DROM offset = 24, data_offset = 0x20, end = 0x1c20.
  // Next segment data_offset = 0x1c28 -> choose irom-addr ending in 0x1c28.
  irom-addr := 0x400d1c28
  irom-bits := make-pattern 0x1000 42
  dram-addr := 0x3ffb0000
  dram-bits := make-pattern 0x500 43

  initial-segments := [
    SegmentSpec drom-addr drom-bits,
    SegmentSpec dram-addr dram-bits,
    SegmentSpec 0 (ByteArray (0x1c28 - (0x20 + drom-bits.size + SEGMENT-HEADER-SIZE + dram-bits.size + SEGMENT-HEADER-SIZE))),
    SegmentSpec irom-addr irom-bits,
  ]
  raw := build-image --segments=initial-segments
  binary := firmware.Esp32Binary raw
  table-addr := binary.extend-drom-address
  binary.patch-extend-drom TEST-UUID table-addr extension

  out-bits := binary.bits
  out-segments := parse-image out-bits

  // Order must be [DROM, IROM, DRAM] with zero padding segments.
  expect-equals 3 out-segments.size
  expect-equals drom-addr out-segments[0].address
  expect-equals irom-addr out-segments[1].address
  expect-equals dram-addr out-segments[2].address

  expected-drom := drom-bits.copy
  firmware.patch-details-esp32 expected-drom TEST-UUID table-addr
  expected-drom += extension

  verify-layout out-segments map
      --expected-mapped=[
        SegmentSpec drom-addr expected-drom,
        SegmentSpec irom-addr irom-bits,
      ]
      --expected-ram=(collect-ram-ranges initial-segments map)

test-gap-4-and-gap-8-after-extended-drom:
  map := firmware.Esp32AddressMap
  [4, 8].do: | target-gap/int |
    drom-addr := 0x3f400020
    drom-bits := make-drom-bits 0x1000 --seed=(50 + target-gap)
    extension := make-drom-extension 0x800 0x400  // 0xc00 bytes.
    // Extended DROM ends at 0x1c20; next segment data_offset would be 0x1c28.
    // Set irom-addr = 0x400d1c28 + target-gap so gap == target-gap (4 or 8)!
    irom-addr := 0x400d1c28 + target-gap
    irom-bits := make-pattern 0x1000 55
    dram-addr := 0x3ffb0000
    dram-bits := make-pattern 0x400 56

    pad-size := (irom-addr % MMU-PAGE-SIZE) - (0x20 + drom-bits.size + SEGMENT-HEADER-SIZE + dram-bits.size + SEGMENT-HEADER-SIZE)
    initial-segments := [
      SegmentSpec drom-addr drom-bits,
      SegmentSpec dram-addr dram-bits,
      SegmentSpec 0 (ByteArray pad-size),
      SegmentSpec irom-addr irom-bits,
    ]
    raw := build-image --segments=initial-segments
    binary := firmware.Esp32Binary raw
    table-addr := binary.extend-drom-address
    binary.patch-extend-drom TEST-UUID table-addr extension

    out-bits := binary.bits
    out-segments := parse-image out-bits

    // DROM must have been padded by target-gap bytes (not +64 KiB!).
    expect-equals 3 out-segments.size
    expect-equals (drom-bits.size + extension.size + target-gap) out-segments[0].size
    expect-equals irom-addr out-segments[1].address
    expect-equals (irom-addr % MMU-PAGE-SIZE) (out-segments[1].data-offset % MMU-PAGE-SIZE)
    expect-equals dram-addr out-segments[2].address

    // Check that the DROM extension header's free size & checksum were updated
    // so `parts` covers the whole image contiguously with zero holes!
    parts := binary.parts out-bits
    verify-contiguous-parts parts out-bits.size
    config-part := parts[2]
    expect-equals "config" config-part["type"]
    expect-equals (0x400 + target-gap) (config-part["to"] - config-part["from"])

    // Verify all RAM bytes preserved.
    verify-layout out-segments map
        --expected-mapped=[
          SegmentSpec drom-addr out-segments[0].bits,
          SegmentSpec irom-addr irom-bits,
        ]
        --expected-ram=(collect-ram-ranges initial-segments map)

    // And verify remove-drom-extension cleanly restores the unextended DROM size!
    binary.remove-drom-extension out-bits
    restored-segments := parse-image binary.bits
    restored-drom := null
    restored-segments.do: | seg/ParsedSegment |
      if seg.address == drom-addr: restored-drom = seg
    expect-not-null restored-drom
    expect-equals drom-bits.size restored-drom.size

test-gap-4-and-gap-8-not-after-extended-drom:
  map := firmware.Esp32AddressMap

  // Case 1: result is empty (first mapped segment has gap == 4 or gap == 8).
  // Initial offset is 24 -> first segment data_offset is 32 = 0x20.
  // So drom-addr ending in 0x24 gives gap == 4; 0x28 gives gap == 8.
  [4, 8].do: | target-gap/int |
    drom-addr := 0x3f400020 + target-gap
    drom-bits := make-drom-bits 0x1000 --seed=(60 + target-gap)
    irom-addr := 0x400d0020
    irom-bits := make-pattern 0x1000 61
    dram-addr := 0x3ffb0000
    dram-bits := make-pattern 0x4000 62

    // Build an initial image with DROM aligned on page 1 (+0x20+target-gap)
    // using a padding segment at the beginning.
    init-pad := MMU-PAGE-SIZE + target-gap - SEGMENT-HEADER-SIZE
    irom-pad := MMU-PAGE-SIZE - (drom-bits.size + SEGMENT-HEADER-SIZE + target-gap) - SEGMENT-HEADER-SIZE
    initial-segments := [
      SegmentSpec 0 (ByteArray init-pad),
      SegmentSpec drom-addr drom-bits,
      SegmentSpec 0 (ByteArray irom-pad),
      SegmentSpec irom-addr irom-bits,
      SegmentSpec dram-addr dram-bits,
    ]
    raw := build-image --segments=initial-segments
    binary := firmware.Esp32Binary raw
    extension := make-drom-extension 0x800 0x400
    table-addr := binary.extend-drom-address
    binary.patch-extend-drom TEST-UUID table-addr extension

    out-bits := binary.bits
    out-segments := parse-image out-bits

    expected-drom := drom-bits.copy
    firmware.patch-details-esp32 expected-drom TEST-UUID table-addr
    expected-drom += extension

    verify-layout out-segments map
        --expected-mapped=[
          SegmentSpec drom-addr expected-drom,
          SegmentSpec irom-addr irom-bits,
        ]
        --expected-ram=(collect-ram-ranges initial-segments map)

  // Case 2: result.last.address != extended (IROM comes before DROM, or
  // remove-drom-extension leaves gap == 4/8 after unextended DROM).
  [4, 8].do: | target-gap/int |
    drom-addr := 0x3f400020
    drom-bits := make-drom-bits 0x1000 --seed=(70 + target-gap)
    // Choose irom-addr so that after remove-drom-extension (DROM shrunk back
    // to 0x1000 bytes, ending at 0x1020 -> next data_offset 0x1028),
    // gap to irom-addr is target-gap (4 or 8)!
    irom-addr := 0x400d1028 + target-gap
    irom-bits := make-pattern 0x1000 71
    dram-addr := 0x3ffb0000
    dram-bits := make-pattern 0x2000 72

    // Start with an extended DROM (+0x800 bytes), then call remove-drom-extension!
    extension := make-drom-extension 0x400 0x400
    extended-drom := drom-bits.copy
    table-addr := drom-addr + drom-bits.size
    firmware.patch-details-esp32 extended-drom TEST-UUID table-addr
    extended-drom += extension

    // Align IROM after extended DROM.
    gap-to-irom := ((irom-addr - (0x20 + extended-drom.size + SEGMENT-HEADER-SIZE)) % MMU-PAGE-SIZE)
    if gap-to-irom < 0: gap-to-irom += MMU-PAGE-SIZE
    pad-size := gap-to-irom - SEGMENT-HEADER-SIZE
    initial-segments := [
      SegmentSpec drom-addr extended-drom,
      SegmentSpec 0 (ByteArray pad-size),
      SegmentSpec irom-addr irom-bits,
      SegmentSpec dram-addr dram-bits,
    ]
    raw := build-image --segments=initial-segments
    binary := firmware.Esp32Binary raw
    binary.remove-drom-extension raw

    out-bits := binary.bits
    out-segments := parse-image out-bits

    // Unextended DROM MUST NOT be padded by target-gap bytes!
    expected-unextended := drom-bits.copy
    firmware.patch-details-esp32 expected-unextended TEST-UUID table-addr
    verify-layout out-segments map
        --expected-mapped=[
          SegmentSpec drom-addr expected-unextended,
          SegmentSpec irom-addr irom-bits,
        ]
        --expected-ram=(collect-ram-ranges initial-segments map)

  // Case 3: result.last.address != extended during patch-extend-drom
  // (IROM comes before DROM, with gap == 4 or 8 between IROM and DROM).
  [4, 8].do: | target-gap/int |
    irom-addr := 0x400d0020
    irom-bits := make-pattern 0x1000 (75 + target-gap)
    // IROM ends at 0x1020 -> next segment data_offset is 0x1028.
    // Set drom-addr ending in 0x1028 + target-gap so gap == 4 or 8 after IROM!
    drom-addr := 0x3f401028 + target-gap
    drom-bits := make-drom-bits 0x1000 --seed=(76 + target-gap)
    dram-addr := 0x3ffb0000
    dram-bits := make-pattern 0x2000 77

    init-pad := MMU-PAGE-SIZE + target-gap - SEGMENT-HEADER-SIZE
    initial-segments := [
      SegmentSpec irom-addr irom-bits,
      SegmentSpec 0 (ByteArray init-pad),
      SegmentSpec drom-addr drom-bits,
      SegmentSpec dram-addr dram-bits,
    ]
    raw := build-image --segments=initial-segments
    binary := firmware.Esp32Binary raw
    extension := make-drom-extension 0x800 0x400
    table-addr := binary.extend-drom-address
    binary.patch-extend-drom TEST-UUID table-addr extension

    out-bits := binary.bits
    out-segments := parse-image out-bits

    // IROM MUST NOT be padded by target-gap bytes!
    expected-drom := drom-bits.copy
    firmware.patch-details-esp32 expected-drom TEST-UUID table-addr
    expected-drom += extension
    verify-layout out-segments map
        --expected-mapped=[
          SegmentSpec irom-addr irom-bits,
          SegmentSpec drom-addr expected-drom,
        ]
        --expected-ram=(collect-ram-ranges initial-segments map)

test-segment-splitting-and-padding:
  map := firmware.Esp32AddressMap
  drom-addr := 0x3f400020
  irom-addr := 0x400d8020  // 0x8000 bytes after DROM start.
  drom-bits := make-drom-bits 0x1000 --seed=81
  irom-bits := make-pattern 0x1000 82

  // Case A: First RAM segment leaves rest == 4 (unusable), second RAM segment
  // fits cleanly with rest >= 12, and third RAM segment is split to fill the rest.
  // After extending DROM by 0x1000 -> DROM size is 0x2000, ends at 0x2020.
  // Next data_offset = 0x2028; target irom data_offset = 0x8020.
  // Gap = 0x8020 - 0x2028 = 0x5ff8.
  // seg1 size = 0x5fec -> 8 + 0x5fec = 0x5ff4 -> rest = 4 (MUST be skipped!).
  // seg2 size = 0x1000 -> 8 + 0x1000 = 0x1008 -> rest = 0x4ff0 >= 12 (placed whole!).
  // Remaining gap = 0x4ff0 -> size needed = 0x4fe8. seg1 (0x5fec > 0x4fe8) is split!
  extension := make-drom-extension 0x800 0x800
  seg1-addr := 0x3ffb0000
  seg1-bits := make-pattern 0x5fec 83
  seg2-addr := 0x40080000
  seg2-bits := make-pattern 0x1000 84

  init-gap := 0x8020 - (0x20 + drom-bits.size + SEGMENT-HEADER-SIZE)
  initial-segments := [
    SegmentSpec drom-addr drom-bits,
    SegmentSpec 0 (ByteArray (init-gap - SEGMENT-HEADER-SIZE)),
    SegmentSpec irom-addr irom-bits,
    SegmentSpec seg1-addr seg1-bits,
    SegmentSpec seg2-addr seg2-bits,
  ]
  raw := build-image --segments=initial-segments
  binary := firmware.Esp32Binary raw
  table-addr := binary.extend-drom-address
  binary.patch-extend-drom TEST-UUID table-addr extension

  out-bits := binary.bits
  out-segments := parse-image out-bits

  // Must have: [DROM, seg2 (whole), seg1_part1, IROM, seg1_part2] with zero padding!
  expect-equals 5 out-segments.size
  out-segments.do: | seg/ParsedSegment |
    expect (seg.address != 0)
  expect-equals seg2-addr out-segments[1].address
  expect-equals seg2-bits.size out-segments[1].size
  expect-equals seg1-addr out-segments[2].address
  expect-equals 0x4fe8 out-segments[2].size
  expect-equals irom-addr out-segments[3].address
  expect-equals (seg1-addr + 0x4fe8) out-segments[4].address
  expect-equals (seg1-bits.size - 0x4fe8) out-segments[4].size

  expected-drom := drom-bits.copy
  firmware.patch-details-esp32 expected-drom TEST-UUID table-addr
  expected-drom += extension

  verify-layout out-segments map
      --expected-mapped=[
        SegmentSpec drom-addr expected-drom,
        SegmentSpec irom-addr irom-bits,
      ]
      --expected-ram=(collect-ram-ranges initial-segments map)

  // Case B: Insufficient RAM data to fill gap -> single address == 0 padding segment emitted.
  small-ram-addr := 0x3ffb0000
  small-ram-bits := make-pattern 0x100 85
  initial-segments-b := [
    SegmentSpec drom-addr drom-bits,
    SegmentSpec 0 (ByteArray (init-gap - SEGMENT-HEADER-SIZE)),
    SegmentSpec irom-addr irom-bits,
    SegmentSpec small-ram-addr small-ram-bits,
  ]
  raw-b := build-image --segments=initial-segments-b
  binary-b := firmware.Esp32Binary raw-b
  table-addr-b := binary-b.extend-drom-address
  binary-b.patch-extend-drom TEST-UUID table-addr-b extension

  out-bits-b := binary-b.bits
  out-segments-b := parse-image out-bits-b

  // Expected: [DROM, small-ram, pad(address=0), IROM].
  expect-equals 4 out-segments-b.size
  expect-equals drom-addr out-segments-b[0].address
  expect-equals small-ram-addr out-segments-b[1].address
  expect-equals 0 out-segments-b[2].address
  expect-equals irom-addr out-segments-b[3].address

  verify-layout out-segments-b map
      --expected-mapped=[
        SegmentSpec drom-addr expected-drom,
        SegmentSpec irom-addr irom-bits,
      ]
      --expected-ram=(collect-ram-ranges initial-segments-b map)

test-max-segments-limit:
  drom-addr := 0x3f400020
  drom-bits := make-drom-bits 0x1000 --seed=91
  irom-bits := make-pattern 0x1000 92

  // Start with 16 segments: DROM, IROM (with gap == 0 so no padding is needed),
  // and 14 non-adjacent small RAM segments. Extending DROM by 0x100 bytes opens
  // a ~0xff00 gap that all 14 RAM segments cannot fill, forcing a 17th (padding)
  // segment and exceeding MAX-SEGMENTS_ (16).
  initial-segments := [
    SegmentSpec drom-addr drom-bits,
    // DROM ends at 0x1020 -> IROM at 0x400d1028 has gap == 0.
    SegmentSpec 0x400d1028 irom-bits,
  ]
  14.repeat: | i |
    // Non-adjacent RAM addresses so they cannot be merged.
    initial-segments.add (SegmentSpec (0x3ffb0000 + i * 0x200) (make-pattern 0x100 (100 + i)))
  expect-equals 16 initial-segments.size

  raw := build-image --segments=initial-segments
  binary := firmware.Esp32Binary raw
  extension := make-drom-extension 0x80 0x80
  table-addr := binary.extend-drom-address

  expect-throw "too many segments: 17":
    binary.patch-extend-drom TEST-UUID table-addr extension

test-unaligned-extension-rejected:
  drom-addr := 0x3f400020
  drom-bits := make-drom-bits 0x1000 --seed=120
  raw := build-image --segments=[SegmentSpec drom-addr drom-bits]
  binary := firmware.Esp32Binary raw
  table-addr := binary.extend-drom-address
  [1, 2, 3, 5].do: | bad-size/int |
    expect-throw "cannot extend with unaligned data":
      binary.patch-extend-drom TEST-UUID table-addr (ByteArray bad-size)
