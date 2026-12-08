// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by the LGPL-2.1 license in LICENSE.

import crypto.sha256
import encoding.hex
import encoding.json
import host.directory
import host.file
import io
import io show LITTLE-ENDIAN
import tar

import .nrf-openocd
import .zephyr as zephyr

APPLICATION-FLASH-SIZE ::= 0x100000
LEGACY-CODE-SIZE ::= 0xdc000
NETWORK-ADDRESS ::= 0x01000000
NETWORK-LIMIT ::= 0x40000
BUNDLE-LIMIT ::= APPLICATION-FLASH-SIZE + NETWORK-LIMIT + 0x10000
FLASH-PAGE-SIZE ::= 4096

/** Describes the flash partitions declared by the nRF5340 firmware. */
class FlashGeometry:
  code-address/int
  code-size/int
  storage-address/int
  storage-size/int
  settings-address/int
  settings-size/int

  constructor .code-address .code-size
      --.storage-address=0 --.storage-size=0
      --.settings-address=0 --.settings-size=0:
    if not valid-region_ code-address code-size or code-size == 0 or
        not valid-region_ storage-address storage-size or
        not valid-region_ settings-address settings-size or
        (storage-size != 0 and storage-size < 3 * FLASH-PAGE-SIZE) or
        (overlap_ code-address code-size storage-address storage-size) or
        (overlap_ code-address code-size settings-address settings-size) or
        (overlap_ storage-address storage-size settings-address settings-size):
      throw "Invalid nRF5340 flash partition layout"

  static from-binary binary/ByteArray scan-size/int -> FlashGeometry:
    // The marker and end word are emitted together by nrf-flash-layout.c.
    found/FlashGeometry? := null
    for at := 0; at + 36 <= scan-size; at += 4:
      if (LITTLE-ENDIAN.uint32 binary at) != 0x54494f54 or
          (LITTLE-ENDIAN.uint32 binary (at + 4)) != 0x3146524e or
          (LITTLE-ENDIAN.uint32 binary (at + 32)) != 0x3146524e:
        continue
      if found: throw "Ambiguous nRF5340 flash partition layout"
      found = FlashGeometry (LITTLE-ENDIAN.uint32 binary (at + 8))
          (LITTLE-ENDIAN.uint32 binary (at + 12))
          --storage-address=(LITTLE-ENDIAN.uint32 binary (at + 16))
          --storage-size=(LITTLE-ENDIAN.uint32 binary (at + 20))
          --settings-address=(LITTLE-ENDIAN.uint32 binary (at + 24))
          --settings-size=(LITTLE-ENDIAN.uint32 binary (at + 28))
    // Raw images from the original Ebyte port have no partition descriptor.
    // Retain their flash behavior without assuming a storage partition.
    return found or (FlashGeometry 0 LEGACY-CODE-SIZE)

  registry-capacity -> int:
    return storage-size == 0 ? 0 : storage-size - 2 * FLASH-PAGE-SIZE

  static valid-region_ address/int size/int -> bool:
    if size == 0: return address == 0
    return address >= 0 and size > 0 and address + size <= APPLICATION-FLASH-SIZE and
        address % FLASH-PAGE-SIZE == 0 and size % FLASH-PAGE-SIZE == 0

  static overlap_ left/int left-size/int right/int right-size/int -> bool:
    return left-size != 0 and right-size != 0 and left < right + right-size and right < left + left-size

/**
Validates an application binary and returns its nRF5340 flash geometry.

The code partition stops before the persistent Zephyr settings and Toit
  storage partitions.
*/
validate-application binary/ByteArray --scan-size/int=binary.size -> FlashGeometry:
  if not 8 <= binary.size <= APPLICATION-FLASH-SIZE:
    throw "nRF5340 application firmware exceeds the application flash"
  geometry := FlashGeometry.from-binary binary scan-size
  if binary.size > geometry.code-size:
    throw "nRF5340 application firmware exceeds its code partition"
  stack := LITTLE-ENDIAN.uint32 binary 0
  entry := LITTLE-ENDIAN.uint32 binary 4
  offset := (entry & ~1) - geometry.code-address
  if not 0x20000000 < stack <= 0x20080000 or stack % 8 != 0 or
      entry & 1 == 0 or not 8 <= offset < binary.size:
    throw "Invalid nRF5340 application vector table"
  return geometry

/** Records the validated bytes of both available cores. */
class FlashImages:
  application/ByteArray
  network/ByteArray?
  geometry/FlashGeometry

  constructor .application --.network=null --scan-size/int=application.size:
    geometry = validate-application application --scan-size=scan-size
    if network: zephyr.validate-nrf5340-controller network

  constructor.from-files path/string --network-path/string?=null:
    if path.ends-with ".tar":
      if network-path: throw "A firmware bundle already supplies its network image"
      return load-bundle (read-firmware path BUNDLE-LIMIT)
    application := read-firmware path APPLICATION-FLASH-SIZE
    network := network-path ? (read-firmware network-path NETWORK-LIMIT) : null
    return FlashImages application --network=network

  stage directory-path/string -> List:
    tcl-path directory-path
    staging := directory.mkdtemp "$directory-path/images-"
    records := []
    paths := []
    add := :: |name/string data/ByteArray address/int|
      path := "$staging/$name"
      file.write-contents data --path=path
      relative := path[directory-path.size + 1..]
      records.add (image-record relative data address)
      paths.add path
    add.call "application.bin" application geometry.code-address
    if network: add.call "network.bin" network NETWORK-ADDRESS
    file.write-contents (json.encode records) --path="$directory-path/images.json"
    return paths

  program openocd/OpenOcd log-dir/string --adapter-speed/int=250 -> none:
    if adapter-speed <= 0: throw "Adapter speed must be positive"
    directory.mkdir --recursive log-dir
    absolute := directory.realpath log-dir
    paths := stage absolute
    variables := ["set TOIT_FLASH_DISCARD_RAM 1"]
    if network: variables.add "set TOIT_NETWORK_CORE 1; set TOIT_FLASH_NETWORK 1"
    network-path := paths.size == 2 ? paths[1] : null
    openocd.run-batch
        (programming-commands paths[0] adapter-speed
            --application-address=geometry.code-address
            --network-path=network-path)
        "$absolute/flash.log"
        --variables=variables
        --timeout-ms=(network ? 180_000 : 120_000)

read-firmware path/string limit/int -> ByteArray:
  stat := file.stat path
  if not stat or stat[file.ST-TYPE] != file.REGULAR-FILE:
    throw "Expected a regular firmware file: $path"
  if not 0 < (file.size path) <= limit:
    throw "Firmware file is empty or exceeds $limit bytes: $path"
  bytes := file.read-contents path
  if bytes.size > limit: throw "Firmware file exceeds $limit bytes: $path"
  return bytes

image-record name/string bytes/ByteArray address/int -> Map:
  return {
    "file": name,
    "address": address,
    "size": bytes.size,
    "sha256": hex.encode (sha256.sha256 bytes),
  }

bundle-manifest application/ByteArray network/ByteArray --scan-size/int=application.size -> Map:
  geometry := validate-application application --scan-size=scan-size
  return {
    "format": 1,
    "target": "nrf5340",
    "application": image-record "application.bin" application geometry.code-address,
    "network": image-record "network.bin" network NETWORK-ADDRESS,
  }

/** Reads a three-member uncompressed firmware bundle without extracting paths. */
load-bundle data/ByteArray -> FlashImages:
  if data.size > BUNDLE-LIMIT: throw "Firmware bundle is too large"
  limits := {"manifest.json": 8192, "application.bin": APPLICATION-FLASH-SIZE, "network.bin": NETWORK-LIMIT}
  files := {:}
  offset := 0
  archive := tar.Reader (io.Reader data)
  archive.do: |header/tar.Header bytes/ByteArray|
    // Reject long links and other hidden entries, and check the physical header.
    physical := data[offset..offset + 512]
    type := physical[156]
    if (type != 0 and type != tar.TYPE-REGULAR-FILE) or header.type != type:
      throw "Invalid firmware bundle member type"
    checksum := 0
    512.repeat: |index|
      checksum += 148 <= index < 156 ? ' ' : physical[index]
    expected := int.parse ((physical[148..156].to-string.split "\0")[0].trim) --radix=8
    if checksum != expected: throw "Invalid firmware bundle header checksum"
    limit := limits.get header.name
    if not limit or files.contains header.name or not 0 < bytes.size <= limit:
      throw "Invalid or duplicate firmware bundle member: $(header.name)"
    files[header.name] = bytes
    offset += 512 + (round-up bytes.size 512)
  if files.size != limits.size or offset + 1024 > data.size:
    throw "Firmware bundle must contain exactly manifest.json, application.bin and network.bin"
  for at := offset; at < data.size; at++:
    if data[at] != 0: throw "Unexpected data after the firmware bundle"
  application := files["application.bin"]
  network := files["network.bin"]
  manifest := json.decode files["manifest.json"]
  if not manifest is Map or not (manifest.get "format") is int or
      (manifest.get "format") != 1 or (manifest.get "target") != "nrf5340":
    throw "Unsupported firmware bundle target or format"
  images := FlashImages application --network=network
  verify-record_ ((manifest.get "application")) "application.bin" application images.geometry.code-address
  verify-record_ ((manifest.get "network")) "network.bin" network NETWORK-ADDRESS
  return images

verify-record_ record/any name/string bytes/ByteArray address/int -> none:
  if not record is Map or (record.get "file") != name or
      not (record.get "address") is int or (record.get "address") != address or
      not (record.get "size") is int or (record.get "size") != bytes.size or
      (record.get "sha256") != (hex.encode (sha256.sha256 bytes)):
    throw "Firmware bundle image metadata or hash mismatch: $name"

/** Builds an ordered program/verify sequence without touching UICR or storage. */
programming-commands application-path/string speed/int
    --application-address/int=0 --network-path/string?=null -> List:
  if speed <= 0: throw "Adapter speed must be positive"
  application := tcl-path application-path
  commands := ["adapter speed $speed", "reset halt"]
  if network-path:
    network := tcl-path network-path
    // Probe the network target before programming either firmware image.
    commands.add-all [
      "nrf53.cpuapp mww 0x50005618 1",
      "nrf53.cpuapp mww 0x50005614 0",
      "nrf53.cpuapp mww 0x50005614 1",
      "nrf53.cpunet arp_examine",
      "nrf53.cpunet mww 0xe000edfc 0x01000501",
      "nrf53.cpuapp mww 0x50005614 0",
      "nrf53.cpuapp mww 0x50005618 0",
      "nrf53.cpunet arp_poll",
      "nrf53.cpunet arp_waitstate halted 2000",
      "targets nrf53.cpunet",
      "flash write_image erase $network 0x01000000 bin",
      "verify_image $network 0x01000000 bin",
      "targets nrf53.cpuapp",
      "nrf53.cpuapp mww 0x50005614 1",
    ]
  commands.add-all [
    "flash write_image erase $application $application-address bin",
    "verify_image $application $application-address bin",
    "reset run",
    "shutdown",
  ]
  return commands
