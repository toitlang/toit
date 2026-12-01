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
STORAGE-BASE ::= 0xe0000
STORAGE-SIZE ::= 0x20000
REGISTRY-CAPACITY ::= STORAGE-SIZE - 2 * PAGE-SIZE
HEADER-SIZE ::= 48
MARKER ::= 0xdeadface
JOURNAL-MAGIC ::= 0x544f4954
DATA-UUID ::= hex.decode "3d298596637f439cb65190fdcbc0df9a"

/** Obtains the SDK identity from an nRF5340 application firmware binary. */
firmware-sdk binary/ByteArray -> Uuid:
  flash.validate-application binary
  error := catch:
    layout := zephyr.Layout binary
    if layout.load-address != 0 or layout.limit != flash.FIRMWARE-LIMIT:
      throw "Expected the nRF5340 application flash layout"
    return layout.sdk-uuid
  if error != "Missing Zephyr layout descriptor; rebuild the native firmware": throw error
  // Firmware from before the layout descriptor carried the same SDK identity
  // in each bundled program header.
  sdk/Uuid? := null
  for at := PAGE-SIZE; at + PAGE-SIZE <= binary.size; at += PAGE-SIZE:
    marker := LITTLE-ENDIAN.uint32 binary at
    used := LITTLE-ENDIAN.uint32 binary (at + 4)
    free := LITTLE-ENDIAN.uint32 binary (at + 8)
    count := LITTLE-ENDIAN.uint32 binary (at + 12)
    checksum := LITTLE-ENDIAN.uint32 binary (at + 16)
    if marker != 0x98dfc301 or (marker ^ used ^ free ^ count ^ checksum) != 0xb3147ee9:
      continue
    if sdk or free != 0 or not 1 <= count <= (PAGE-SIZE - 20) / 8 or
        used % PAGE-SIZE != 0 or at + used > binary.size:
      throw "Invalid bundled Zephyr extension"
    next := at + PAGE-SIZE
    count.repeat: |index|
      address := LITTLE-ENDIAN.uint32 binary (at + 20 + index * 8)
      size := LITTLE-ENDIAN.uint32 binary (at + 24 + index * 8)
      if address != next or size == 0 or size % PAGE-SIZE != 0 or next + size > at + used:
        throw "Invalid Zephyr embedded image bounds"
      if not sdk: sdk = Uuid binary[next + 32..next + 48]
      zephyr.validate-program binary[next..next + size] sdk
      next += size
    if next != at + used: throw "Unexpected data after bundled images"
  if not sdk: throw "Expected one Toit embedded image extension"
  return sdk

/** A validated relocatable 32-bit Toit container. */
class DeploymentImage:
  encoded_/ByteArray
  id/Uuid
  size/int
  has-assets/bool

  constructor encoded/ByteArray sdk/Uuid:
    if encoded.is-empty or encoded.size % 132 != 0:
      throw "Expected a relocatable 32-bit Toit image (132-byte chunks)"
    size = encoded.size / 132 * 128
    if size % PAGE-SIZE != 0 or size > REGISTRY-CAPACITY:
      throw "Image must be page aligned and fit in the registry"
    if encoded[36..52] != sdk.to-byte-array:
      throw "Image SDK does not match the running firmware"
    has-assets = zephyr.validate-relocatable encoded sdk
    id = Uuid encoded[12..28]
    encoded_ = encoded.copy

  relocate address/int flags/int data/int -> ByteArray:
    if address % PAGE-SIZE != 0 or not STORAGE-BASE <= address <= STORAGE-BASE + REGISTRY-CAPACITY - size:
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

allocation-size_ storage/ByteArray offset/int kind/int -> int:
  size := (LITTLE-ENDIAN.uint16 storage (offset + 30)) * PAGE-SIZE
  if size == 0 or offset + size > REGISTRY-CAPACITY:
    throw "Allocation extends outside its flash partition"
  if kind == 0 and (storage[offset + 24] & 0x80) != 0:
    if offset + size + 4 > REGISTRY-CAPACITY: throw "Missing program assets length"
    size += round-up (4 + (LITTLE-ENDIAN.uint32 storage (offset + size))) PAGE-SIZE
    if offset + size > REGISTRY-CAPACITY: throw "Program assets extend outside their flash partition"
  return size

/** Scans all allocations, preserving incompatible programs and data. */
scan-storage storage/ByteArray sdk/Uuid -> List:
  if storage.size != STORAGE-SIZE: throw "Incomplete storage read"
  descriptor := storage[REGISTRY-CAPACITY..REGISTRY-CAPACITY + 16]
  if (LITTLE-ENDIAN.uint32 descriptor 12) == JOURNAL-MAGIC and
      (LITTLE-ENDIAN.uint32 descriptor 8) == (crc32 descriptor[..8] JOURNAL-MAGIC):
    throw "Storage journal needs recovery; boot the firmware before deploying"
  allocations := []
  sdk-bytes := sdk.to-byte-array
  offset := 0
  while offset < REGISTRY-CAPACITY:
    header := storage[offset..offset + HEADER-SIZE]
    kind := header[29]
    if (LITTLE-ENDIAN.uint32 header 0) != MARKER:
      offset += PAGE-SIZE
      continue
    seed := kind == 1 ? MARKER : (header-seed_ (STORAGE-BASE + offset))
    if (LITTLE-ENDIAN.uint32 header 4) != (crc32 header[8..] seed):
      offset += PAGE-SIZE
      continue
    if (kind != 0 and kind != 1) or (kind == 1 and header[32..48] != DATA-UUID):
      throw "Unsupported allocation format; refusing to overwrite it"
    size := allocation-size_ storage offset kind
    allocations.add {
      "id": (Uuid header[8..24]).stringify,
      "offset": offset,
      "address": STORAGE-BASE + offset,
      "size": size,
      "kind": kind == 0 ? "program" : "data",
      "flags": header[24],
      "data": LITTLE-ENDIAN.uint32 header 25,
      "compatible": kind == 1 or header[32..48] == sdk-bytes,
    }
    offset += size
  return allocations

free-slot allocations/List size/int -> int:
  end := 0
  allocations.do: |allocation/Map|
    if allocation["offset"] - end >= size: return end
    end = allocation["offset"] + allocation["size"]
  if REGISTRY-CAPACITY - end >= size: return end
  throw "No contiguous space for this image; no allocations were erased"

read-words debug/Debugger address/int count/int -> List:
  words := (debug.call "nrf53.cpuapp read_memory $address 32 $count").split " "
  if words.size != count: throw "Incomplete SWD memory read"
  return words.map:
    if it.starts-with "0x": int.parse it[2..] --radix=16
    else: int.parse it

read-storage_ debug/Debugger path/string -> ByteArray:
  data := ByteArray STORAGE-SIZE
  // Keep reads below the FTDI driver's large queued-transfer path.
  for offset := 0; offset < STORAGE-SIZE; offset += 256:
    words := read-words debug (STORAGE-BASE + offset) 64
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
operate debug/Debugger firmware-path/string sdk/Uuid run-dir/string
    --install/DeploymentImage?=null --uninstall/Uuid?=null --flags/int=1 --data/int=0 -> Map:
  if install and uninstall: throw "Choose exactly one deployment action"
  if not 0 <= flags <= 0x7f or not 0 <= data <= 0xffffffff:
    throw "Invalid image flags or metadata"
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
    debug.call "verify_image $firmware 0 bin"
    before := read-storage_ debug "$run-dir/storage-before.bin"
    allocations := scan-storage before sdk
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
        offset = free-slot allocations install.size
        address := STORAGE-BASE + offset
        bits := install.relocate address flags data
        restart-safe = false
        program_ debug address bits run-dir
        expected.replace offset bits
        result["changed"] = true
      result["id"] = identity
      result["address"] = STORAGE-BASE + offset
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
    after := read-storage_ debug "$run-dir/storage-after.bin"
    if after != expected:
      throw "Storage changed outside the planned operation; see before/after backups"
    debug.call "verify_image $firmware 0 bin"
    result["allocations"] = scan-storage after sdk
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
