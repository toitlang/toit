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

FIRMWARE-LIMIT ::= 0xdc000
NETWORK-ADDRESS ::= 0x01000000
NETWORK-LIMIT ::= 0x40000
BUNDLE-LIMIT ::= FIRMWARE-LIMIT + NETWORK-LIMIT + 0x10000

/**
Validates an application binary for the nRF5340 bring-up board.

The code partition stops before the persistent Zephyr settings and Toit
  storage partitions.
*/
validate-application binary/ByteArray -> none:
  if not 8 <= binary.size <= FIRMWARE-LIMIT:
    throw "nRF5340 application firmware must fit in the 880 KiB firmware partition"
  stack := LITTLE-ENDIAN.uint32 binary 0
  entry := LITTLE-ENDIAN.uint32 binary 4
  if not 0x20000000 < stack <= 0x20080000 or stack % 8 != 0 or
      entry & 1 == 0 or not 8 <= (entry & ~1) < binary.size:
    throw "Invalid nRF5340 application vector table"

/** Records the validated bytes of both available cores. */
class FlashImages:
  application/ByteArray
  network/ByteArray?

  constructor .application --.network=null:
    validate-application application
    if network: zephyr.validate-nrf5340-controller network

  constructor.from-files path/string --network-path/string?=null:
    if path.ends-with ".tar":
      if network-path: throw "A firmware bundle already supplies its network image"
      return load-bundle (read-firmware path BUNDLE-LIMIT)
    application := read-firmware path FIRMWARE-LIMIT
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
    add.call "application.bin" application 0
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
        (programming-commands paths[0] adapter-speed --network-path=network-path)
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

bundle-manifest application/ByteArray network/ByteArray -> Map:
  return {
    "format": 1,
    "target": "nrf5340",
    "application": image-record "application.bin" application 0,
    "network": image-record "network.bin" network NETWORK-ADDRESS,
  }

/** Reads a three-member uncompressed firmware bundle without extracting paths. */
load-bundle data/ByteArray -> FlashImages:
  if data.size > BUNDLE-LIMIT: throw "Firmware bundle is too large"
  limits := {"manifest.json": 8192, "application.bin": FIRMWARE-LIMIT, "network.bin": NETWORK-LIMIT}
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
  verify-record_ ((manifest.get "application")) "application.bin" application 0
  verify-record_ ((manifest.get "network")) "network.bin" network NETWORK-ADDRESS
  return FlashImages application --network=network

verify-record_ record/any name/string bytes/ByteArray address/int -> none:
  if not record is Map or (record.get "file") != name or
      not (record.get "address") is int or (record.get "address") != address or
      not (record.get "size") is int or (record.get "size") != bytes.size or
      (record.get "sha256") != (hex.encode (sha256.sha256 bytes)):
    throw "Firmware bundle image metadata or hash mismatch: $name"

/** Builds an ordered program/verify sequence without touching UICR or storage. */
programming-commands application-path/string speed/int
    --network-path/string?=null -> List:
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
    "flash write_image erase $application 0 bin",
    "verify_image $application 0 bin",
    "reset run",
    "shutdown",
  ]
  return commands
