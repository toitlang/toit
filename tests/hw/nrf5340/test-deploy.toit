// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license in tests/LICENSE.

import expect show *
import host.directory
import host.file
import host.os
import io show LITTLE-ENDIAN
import uuid show Uuid

import ....tools.firmware.nrf-deploy
import ....tools.firmware.nrf-flash show FlashGeometry
import ....tools.firmware.nrf-openocd

SDK ::= Uuid (ByteArray 16: it)
GEOMETRY ::= FlashGeometry 0x10000 0xb0000 --storage-address=0xd0000 --storage-size=0x18000
ID ::= Uuid.parse "155f1b6c-1019-4086-9c87-e58bc2672595"

main:
  test-image
  test-storage
  test-interrupted
  executable := os.env.get "OPENOCD_PATH"
  if executable: test-debugger executable
  print "nRF5340 deployment tests passed"

encoded-image --assets/bool=false -> ByteArray:
  data := ByteArray (assets ? 2 : 1) * PAGE-SIZE
  LITTLE-ENDIAN.put-uint32 data 0 MARKER
  data.replace 8 ID.to-byte-array
  LITTLE-ENDIAN.put-uint16 data 30 1
  data.replace 32 SDK.to-byte-array
  LITTLE-ENDIAN.put-uint32 data 48 128
  if assets:
    LITTLE-ENDIAN.put-uint32 data PAGE-SIZE 5
    data.replace (PAGE-SIZE + 4) "hello".to-byte-array
  result := ByteArray data.size / 128 * 132
  LITTLE-ENDIAN.put-uint32 result 0 (1 << 12)
  (data.size / 128).repeat: |index|
    result.replace (index * 132 + 4) data[index * 128..(index + 1) * 128]
  return result

allocation kind/int offset/int size/int --sdk/Uuid=SDK -> ByteArray:
  header := ByteArray HEADER-SIZE
  LITTLE-ENDIAN.put-uint32 header 0 MARKER
  header.replace 8 ID.to-byte-array
  header[29] = kind
  LITTLE-ENDIAN.put-uint16 header 30 (size / PAGE-SIZE)
  header.replace 32 (kind == 1 ? DATA-UUID : sdk.to-byte-array)
  address := ByteArray 4
  LITTLE-ENDIAN.put-uint32 address 0 (GEOMETRY.storage-address + offset)
  seed := kind == 1 ? MARKER : (crc32 address MARKER)
  LITTLE-ENDIAN.put-uint32 header 4 (crc32 header[8..] seed)
  return header

test-image -> none:
  expect-equals 0xcbf43926 (crc32 ("123456789".to-byte-array) 0)
  image := DeploymentImage (encoded-image --assets) SDK GEOMETRY
  address := GEOMETRY.storage-address + 2 * PAGE-SIZE
  bits := image.relocate address 3 0x12345678
  expect-equals address + 128 (LITTLE-ENDIAN.uint32 bits 48)
  expect-equals "hello" bits[PAGE-SIZE + 4..PAGE-SIZE + 9].to-string
  storage := ByteArray GEOMETRY.storage-size --initial=0xff
  storage.replace (2 * PAGE-SIZE) bits
  stored := scan-storage storage SDK GEOMETRY
  expect-equals 1 stored.size
  expect-equals ID.stringify stored.first["id"]
  expect-equals 0x83 stored.first["flags"]
  expect-equals 0x12345678 stored.first["data"]
  plain := encoded-image
  expect-throw "Image SDK does not match the running firmware":
    DeploymentImage plain (Uuid (ByteArray 16)) GEOMETRY
  expect-throw "Expected a relocatable 32-bit Toit image (132-byte chunks)":
    DeploymentImage plain[..plain.size - 1] SDK GEOMETRY
  LITTLE-ENDIAN.put-uint32 plain 52 (PAGE-SIZE + 1)
  expect-throw "Zephyr relocation points outside its program": DeploymentImage plain SDK GEOMETRY
  with-assets := encoded-image --assets
  assets-at := PAGE-SIZE / 128 * 132
  LITTLE-ENDIAN.put-uint32 with-assets (assets-at + 4) PAGE-SIZE
  expect-throw "Invalid Zephyr image or assets size": DeploymentImage with-assets SDK GEOMETRY
  with-assets = encoded-image --assets
  LITTLE-ENDIAN.put-uint32 with-assets assets-at 1
  expect-throw "Zephyr relocation points outside its program": DeploymentImage with-assets SDK GEOMETRY
  [0, GEOMETRY.storage-address - PAGE-SIZE, GEOMETRY.storage-address + 1, GEOMETRY.storage-address + GEOMETRY.registry-capacity].do: |at/int|
    expect-throw "Image destination is outside the registry": image.relocate at 1 0

test-storage -> none:
  storage := ByteArray GEOMETRY.storage-size --initial=0xff
  storage.replace 0 (allocation 1 0 (2 * PAGE-SIZE))
  // A header-looking payload inside data must not become another allocation.
  storage.replace PAGE-SIZE (allocation 0 PAGE-SIZE PAGE-SIZE)
  storage.replace (3 * PAGE-SIZE)
      allocation 0 (3 * PAGE-SIZE) PAGE-SIZE --sdk=(Uuid (ByteArray 16))
  found := scan-storage storage SDK GEOMETRY
  expect-equals [0, 3 * PAGE-SIZE] (found.map: it["offset"])
  expect-equals false found[1]["compatible"]
  expect-equals (2 * PAGE-SIZE) (free-slot found PAGE-SIZE GEOMETRY.registry-capacity)
  expect-equals (4 * PAGE-SIZE) (free-slot found (2 * PAGE-SIZE) GEOMETRY.registry-capacity)
  expect-throw "No contiguous space for this image; no allocations were erased":
    free-slot found GEOMETRY.registry-capacity GEOMETRY.registry-capacity

  storage.replace 0 (allocation 1 0 (GEOMETRY.registry-capacity + PAGE-SIZE))
  expect-throw "Allocation extends outside its flash partition": scan-storage storage SDK GEOMETRY
  storage = ByteArray GEOMETRY.storage-size --initial=0xff
  descriptor := ByteArray 16
  LITTLE-ENDIAN.put-uint32 descriptor 4 123
  LITTLE-ENDIAN.put-uint32 descriptor 8 (crc32 descriptor[..8] JOURNAL-MAGIC)
  LITTLE-ENDIAN.put-uint32 descriptor 12 JOURNAL-MAGIC
  storage.replace GEOMETRY.registry-capacity descriptor
  expect-throw "Storage journal needs recovery; boot the firmware before deploying":
    scan-storage storage SDK GEOMETRY
  LITTLE-ENDIAN.put-uint32 storage (GEOMETRY.registry-capacity + 12) 0xffffffff
  expect-equals 0 (scan-storage storage SDK GEOMETRY).size

class FailedWrite implements Debugger:
  calls/List := []
  healthy -> bool: return true
  call command/string -> string:
    calls.add command
    if command.ends-with "curstate": return "running"
    if command.starts-with "nrf53.cpuapp read_memory ":
      count := int.parse (command.split " ").last
      return (List count: "0xffffffff").join " "
    if command.starts-with "flash write_image erase":
      throw "simulated programming failure"
    return ""

test-interrupted -> none:
  out := directory.mkdtemp "/tmp/nrf-deploy-test-"
  try:
    debug := FailedWrite
    image := DeploymentImage (encoded-image) SDK GEOMETRY
    expect-throw "simulated programming failure":
      operate debug "$out/base.bin" SDK GEOMETRY out --install=image
    expect (debug.calls.contains "verify_image {$out/base.bin} $(GEOMETRY.code-address) bin")
    expect (debug.calls.any: it.starts-with "flash write_image erase {$out/body.bin} $(GEOMETRY.storage-address + HEADER-SIZE) ")
    expect (not (debug.calls.contains "reset run"))
    expect (file.is-file "$out/not-resumed.txt")
  finally:
    directory.rmdir --recursive out

test-debugger executable/string -> none:
  out := directory.mkdtemp "/tmp/nrf-deploy-test-"
  try:
    config := "$out/openocd.cfg"
    file.write-contents """
      noinit
      bindto 127.0.0.1
      gdb port disabled
      telnet port disabled
      tcl port \$TOIT_TCL_PORT
      """
        --path=config
    openocd := OpenOcd --executable=executable --config=config
    openocd.with-debugger "$out/openocd.log": |debug/Debugger|
      expect-equals "hello" (debug.call "format hello")
      expect-throw "ERROR injected": debug.call "error injected"
      expect debug.healthy
      expect-equals "still-connected" (debug.call "format still-connected")
      catch: debug.call "shutdown"
      sleep --ms=50
      error := catch: debug.call "format disconnected"
      expect (error != null)
      expect (not debug.healthy)
      expect-throw "OpenOCD connection is unusable after a transport failure":
        debug.call "resume"

    file.write-contents "no-such-command\n" --path=config
    start := Time.monotonic-us
    error := catch: openocd.with-debugger "$out/failed.log": unreachable
    expect ("$error".contains "OpenOCD stopped with exit code 1")
    // Doesn't wait until the 10 seconds for the start of OpenOCD have passed.
    expect (Time.monotonic-us - start) < 5_000_000
  finally:
    directory.rmdir --recursive out
