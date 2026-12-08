// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by the LGPL-2.1 license in LICENSE.

import crypto.crc
import crypto.sha256
import encoding.hex
import host.file
import io
import io show LITTLE-ENDIAN
import uuid show Uuid

import .relocation show BinaryRelocatedOutput
import .nrf-flash as flash
import .nrf-openocd
import .zephyr as zephyr

PAGE-SIZE ::= zephyr.PAGE-SIZE
HEADER-SIZE ::= 48
MARKER ::= 0xdeadface
JOURNAL-MAGIC ::= 0x544f4954
DATA-UUID ::= hex.decode "3d298596637f439cb65190fdcbc0df9a"

/** Describes the exact nRF5340 firmware required for storage operations. */
class DeploymentFirmware:
  sdk/Uuid
  geometry/flash.FlashGeometry

  constructor binary/ByteArray:
    layout := zephyr.Layout binary
    geometry = flash.validate-application binary --scan-size=layout.extension-offset
    if geometry.registry-capacity == 0:
      throw "Firmware has no nRF5340 storage layout; rebuild it before deploying"
    if layout.load-address != geometry.code-address or layout.limit != geometry.code-address + geometry.code-size:
      throw "Zephyr and nRF5340 code partition layouts disagree"
    sdk = layout.sdk-uuid

/** A validated relocatable 32-bit Toit container. */
class DeploymentImage:
  encoded_/ByteArray
  geometry_/flash.FlashGeometry
  id/Uuid
  size/int
  has-assets/bool

  constructor encoded/ByteArray sdk/Uuid .geometry_:
    if encoded.is-empty or encoded.size % 132 != 0:
      throw "Expected a relocatable 32-bit Toit image (132-byte chunks)"
    size = encoded.size / 132 * 128
    if size % PAGE-SIZE != 0 or size > geometry_.registry-capacity:
      throw "Image must be page aligned and fit in the registry"
    if encoded[36..52] != sdk.to-byte-array:
      throw "Image SDK does not match the running firmware"
    has-assets = zephyr.validate-relocatable encoded sdk
    id = Uuid encoded[12..28]
    encoded_ = encoded.copy

  relocate address/int flags/int data/int -> ByteArray:
    base := geometry_.storage-address
    if address % PAGE-SIZE != 0 or not base <= address <= base + geometry_.registry-capacity - size:
      throw "Image destination is outside the registry"
    if not 0 <= flags <= 0x7f or not 0 <= data <= 0xffffffff:
      throw "Invalid image flags or metadata"
    buffer := io.Buffer
    (BinaryRelocatedOutput buffer address --word-size=4).write encoded_
    bits := buffer.bytes
    bits[24] = flags | (has-assets ? 0x80 : 0)
    LITTLE-ENDIAN.put-uint32 bits 25 data
    LITTLE-ENDIAN.put-uint32 bits 4 (crc32 bits[8..HEADER-SIZE] (header-seed_ address))
    return bits

/** Computes the seeded storage CRC used by the native flash registry. */
crc32 bits/ByteArray seed/int -> int:
  checksum := crc.Crc.little-endian 32
      --polynomial=0xedb88320
      --initial-state=(seed ^ 0xffffffff)
      --xor-result=0xffffffff
  checksum.add bits
  return checksum.get-as-int

header-seed_ address/int -> int:
  bits := ByteArray 4
  LITTLE-ENDIAN.put-uint32 bits 0 address
  return crc32 bits MARKER

allocation-size_ storage/ByteArray offset/int kind/int capacity/int -> int:
  size := (LITTLE-ENDIAN.uint16 storage (offset + 30)) * PAGE-SIZE
  if size == 0 or offset + size > capacity:
    throw "Allocation extends outside its flash partition"
  if kind == 0 and (storage[offset + 24] & 0x80) != 0:
    if offset + size + 4 > capacity: throw "Missing program assets length"
    size += round-up (4 + (LITTLE-ENDIAN.uint32 storage (offset + size))) PAGE-SIZE
    if offset + size > capacity: throw "Program assets extend outside their flash partition"
  return size

/** Scans all allocations, preserving incompatible programs and data. */
scan-storage storage/ByteArray sdk/Uuid geometry/flash.FlashGeometry -> List:
  capacity := geometry.registry-capacity
  base := geometry.storage-address
  if capacity == 0 or storage.size != geometry.storage-size: throw "Incomplete storage read"
  descriptor := storage[capacity..capacity + 16]
  if (LITTLE-ENDIAN.uint32 descriptor 12) == JOURNAL-MAGIC and
      (LITTLE-ENDIAN.uint32 descriptor 8) == (crc32 descriptor[..8] JOURNAL-MAGIC):
    throw "Storage journal needs recovery; boot the firmware before deploying"
  allocations := []
  sdk-bytes := sdk.to-byte-array
  offset := 0
  while offset < capacity:
    header := storage[offset..offset + HEADER-SIZE]
    kind := header[29]
    if (LITTLE-ENDIAN.uint32 header 0) != MARKER:
      offset += PAGE-SIZE
      continue
    seed := kind == 1 ? MARKER : (header-seed_ (base + offset))
    if (LITTLE-ENDIAN.uint32 header 4) != (crc32 header[8..] seed):
      offset += PAGE-SIZE
      continue
    if (kind != 0 and kind != 1) or (kind == 1 and header[32..48] != DATA-UUID):
      throw "Unsupported allocation format; refusing to overwrite it"
    size := allocation-size_ storage offset kind capacity
    allocations.add {
      "id": (Uuid header[8..24]).stringify,
      "offset": offset,
      "address": base + offset,
      "size": size,
      "kind": kind == 0 ? "program" : "data",
      "flags": header[24],
      "data": LITTLE-ENDIAN.uint32 header 25,
      "compatible": kind == 1 or header[32..48] == sdk-bytes,
    }
    offset += size
  return allocations

free-slot allocations/List size/int capacity/int -> int:
  end := 0
  allocations.do: |allocation/Map|
    if allocation["offset"] - end >= size: return end
    end = allocation["offset"] + allocation["size"]
  if capacity - end >= size: return end
  throw "No contiguous space for this image; no allocations were erased"

read-words debug/Debugger address/int count/int -> List:
  words := (debug.call "nrf53.cpuapp read_memory $address 32 $count").split " "
  if words.size != count: throw "Incomplete SWD memory read"
  return words.map:
    if it.starts-with "0x": int.parse it[2..] --radix=16
    else: int.parse it

read-storage_ debug/Debugger path/string geometry/flash.FlashGeometry -> ByteArray:
  data := ByteArray geometry.storage-size
  // Keep reads below the FTDI driver's large queued-transfer path.
  for offset := 0; offset < geometry.storage-size; offset += 256:
    words := read-words debug (geometry.storage-address + offset) 64
    words.size.repeat: |index|
      LITTLE-ENDIAN.put-uint32 data (offset + index * 4) words[index]
  file.write-contents data --path=path
  return data

program_ debug/Debugger address/int bits/ByteArray run-dir/string -> none:
  // Commit the header only after writing and verifying the body.
  body := "$run-dir/body.bin"
  header := "$run-dir/header.bin"
  complete := "$run-dir/installed.bin"
  file.write-contents bits[HEADER-SIZE..] --path=body
  file.write-contents bits[..HEADER-SIZE] --path=header
  file.write-contents bits --path=complete
  body-address := address + HEADER-SIZE
  debug.call "flash write_image erase $(tcl-path body) $body-address bin"
  debug.call "verify_image $(tcl-path body) $body-address bin"
  (read-words debug address (HEADER-SIZE / 4)).do:
    if it != 0xffffffff: throw "Program header was not left erased"
  debug.call "flash write_image $(tcl-path header) $address bin"
  debug.call "verify_image $(tcl-path complete) $address bin"

/** Verifies the installed firmware and applies one storage operation. */
operate debug/Debugger firmware-path/string sdk/Uuid geometry/flash.FlashGeometry run-dir/string
    --install/DeploymentImage?=null --uninstall/Uuid?=null --flags/int=1 --data/int=0 -> Map:
  if install and uninstall: throw "Choose exactly one deployment action"
  if not 0 <= flags <= 0x7f or not 0 <= data <= 0xffffffff:
    throw "Invalid image flags or metadata"
  if geometry.registry-capacity == 0: throw "Firmware has no nRF5340 storage layout"
  base := geometry.storage-address
  firmware := tcl-path firmware-path
  tcl-path run-dir
  debug.call "poll"
  original-state := debug.call "nrf53.cpuapp curstate"
  if original-state != "running" and original-state != "halted":
    throw "Cannot determine target state: $original-state"
  mutating := install or uninstall
  debug.call (mutating ? "reset halt" : "halt")
  restart-safe := true
  try:
    debug.call "verify_image $firmware $(geometry.code-address) bin"
    before := read-storage_ debug "$run-dir/storage-before.bin" geometry
    allocations := scan-storage before sdk geometry
    expected := before.copy
    result := {
      "action": install ? "install" : (uninstall ? "uninstall" : "list"),
      "changed": false,
    }
    if install:
      identity := install.id.stringify
      matches := allocations.filter: it["id"] == identity
      offset := 0
      if not matches.is-empty:
        if matches.size != 1 or matches.first["kind"] != "program":
          throw "Image ID conflicts with existing allocations"
        allocation := matches.first
        offset = allocation["offset"]
        bits := install.relocate allocation["address"] flags data
        if allocation["size"] != bits.size or before[offset..offset + bits.size] != bits:
          throw "Image already installed with different content or flags; uninstall it first"
      else:
        offset = free-slot allocations install.size geometry.registry-capacity
        address := base + offset
        bits := install.relocate address flags data
        restart-safe = false
        program_ debug address bits run-dir
        expected.replace offset bits
        result["changed"] = true
      result["id"] = identity
      result["address"] = base + offset
      result["size"] = install.size
    else if uninstall:
      identity := uninstall.stringify
      matches := allocations.filter: it["id"] == identity
      if (matches.any: it["kind"] != "program"):
        throw "The requested ID belongs to data, not a container"
      matches.do: |allocation/Map|
        restart-safe = false
        debug.call "flash erase_address $(allocation["address"]) $PAGE-SIZE"
        expected.replace allocation["offset"] (ByteArray PAGE-SIZE --initial=0xff)
      result["id"] = identity
      result["changed"] = not matches.is-empty
    after := read-storage_ debug "$run-dir/storage-after.bin" geometry
    if after != expected:
      throw "Storage changed outside the planned operation; see before/after backups"
    debug.call "verify_image $firmware $(geometry.code-address) bin"
    result["allocations"] = scan-storage after sdk geometry
    result["storage_before_sha256"] = hex.encode (sha256.sha256 before)
    result["storage_after_sha256"] = hex.encode (sha256.sha256 after)
    restart-safe = true
    return result
  finally:
    if not restart-safe or not debug.healthy:
      file.write-contents
          "Target was not resumed after incomplete programming or a transport failure.\n"
          --path="$run-dir/not-resumed.txt"
    else if mutating:
      debug.call "reset run"
    else if original-state == "running":
      debug.call "resume"
