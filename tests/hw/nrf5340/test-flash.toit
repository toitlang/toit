// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license in tests/LICENSE.

import encoding.json
import expect show *
import host.directory
import host.file
import host.os
import io
import io show LITTLE-ENDIAN
import tar

import ....tools.firmware.nrf-flash
import ....tools.firmware.nrf-openocd

main:
  application := image
  network := image --network
  test-bundle application network
  test-vectors
  test-partitions network
  test-staging application network
  test-commands
  executable := os.env.get "OPENOCD_PATH"
  if executable: test-openocd executable
  print "nRF5340 flash tests passed"

image --network/bool=false --size/int=256 -> ByteArray:
  bytes := ByteArray size
  LITTLE-ENDIAN.put-uint32 bytes 0 (network ? 0x21001000 : 0x20001000)
  LITTLE-ENDIAN.put-uint32 bytes 4 (network ? 0x01000011 : 0x11)
  return bytes

write-bundle application/ByteArray network/ByteArray manifest/Map
    --extra/string?=null --link/bool=false -> ByteArray:
  buffer := io.Buffer
  writer := tar.Writer buffer
  writer.add "manifest.json" (json.encode manifest)
  writer.add "application.bin" application --type=(link ? tar.TYPE-SYMBOLIC-LINK : tar.TYPE-REGULAR-FILE)
  writer.add "network.bin" network
  if extra: writer.add extra #[]
  writer.close
  return buffer.bytes

test-bundle application/ByteArray network/ByteArray -> none:
  manifest := bundle-manifest application network
  valid := write-bundle application network manifest
  loaded := load-bundle valid
  expect-equals application loaded.application
  expect-equals network loaded.network
  error := catch: load-bundle valid[..100]
  expect (error != null)
  for index := 0; index < 3; index++:
    manifest = bundle-manifest application network
    if index == 0: manifest["format"] = true
    if index == 1: manifest["target"] = "different-board"
    if index == 2: manifest["network"] = []
    error = catch: load-bundle (write-bundle application network manifest)
    expect (error != null)
  cases := [
    ["file", "../outside.bin"],
    ["address", true],
    ["address", 0],
    ["size", 42],
    ["sha256", "incorrect"],
  ]
  cases.do: |case/List|
    manifest = bundle-manifest application network
    manifest["network"][case[0]] = case[1]
    expect-throw "Firmware bundle image metadata or hash mismatch: network.bin":
      load-bundle (write-bundle application network manifest)
  manifest = bundle-manifest application network
  ["../outside.bin", "network.bin", "extra"].do:
    error = catch: load-bundle (write-bundle application network manifest --extra=it)
    expect (error != null)
  expect-throw "Invalid firmware bundle member type":
    load-bundle (write-bundle application network manifest --link)
  bad := application.copy
  bad[25] = 1
  expect-throw "Firmware bundle image metadata or hash mismatch: application.bin":
    load-bundle (write-bundle bad network manifest)
  valid[100] ^= 1
  expect-throw "Invalid firmware bundle header checksum": load-bundle valid

test-vectors -> none:
  validate-application (image --size=LEGACY-CODE-SIZE)
  too-large := image --size=LEGACY-CODE-SIZE + 1
  expect-throw "nRF5340 application firmware exceeds its code partition":
    validate-application too-large
  good := image
  [[0x20001001, 0x11], [0x20001000, 0x10], [0x20001000, 0x101], [0x20001000, 1]].do:
    bad := good.copy
    LITTLE-ENDIAN.put-uint32 bad 0 it[0]
    LITTLE-ENDIAN.put-uint32 bad 4 it[1]
    expect-throw "Invalid nRF5340 application vector table": validate-application bad
  expect-throw "Invalid nRF5340 controller vector table":
    FlashImages good --network=good
  expect-no-throw:
    FlashImages good --network=(image --network --size=NETWORK-LIMIT)

test-partitions network/ByteArray -> none:
  application := image
  LITTLE-ENDIAN.put-uint32 application 4 0x10011
  application.replace 64 "TOITNRF1".to-byte-array
  fields := [0x10000, 0x70000, 0xa0000, 0x30000, 0x80000, 0x4000, 0x3146524e]
  fields.size.repeat: LITTLE-ENDIAN.put-uint32 application (72 + it * 4) fields[it]
  geometry := validate-application application
  expect-equals 0x10000 geometry.code-address
  expect-equals 0xa0000 geometry.storage-address
  expect-equals 0x2e000 geometry.registry-capacity
  expect-equals 0x80000 geometry.settings-address
  manifest := bundle-manifest application network
  expect-equals 0x10000 manifest["application"]["address"]
  bundle := load-bundle (write-bundle application network manifest)
  expect-equals 0x10000 bundle.geometry.code-address
  commands := programming-commands "/tmp/app.bin" 250 --application-address=geometry.code-address
  expect (commands.contains "flash write_image erase {/tmp/app.bin} 65536 bin")
  LITTLE-ENDIAN.put-uint32 application 80 0x70000
  expect-throw "Invalid nRF5340 flash partition layout": validate-application application

test-staging application/ByteArray network/ByteArray -> none:
  out := directory.mkdtemp "/tmp/nrf-flash-test-"
  try:
    images := FlashImages application --network=network
    paths := images.stage out
    expect-equals [application, network] (paths.map: file.read-contents it)
    records := json.decode (file.read-contents "$out/images.json")
    expect-equals [0, NETWORK-ADDRESS] (records.map: it["address"])
    records.do: |record/Map|
      contents := file.read-contents "$out/$(record["file"])"
      expected := image-record record["file"] contents record["address"]
      record.keys.do: expect-equals record[it] expected[it]
  finally:
    directory.rmdir --recursive out

test-commands -> none:
  app := "/tmp/app.bin"
  net := "/tmp/net.bin"
  commands := programming-commands app 250 --network-path=net
  probe := commands.index-of "nrf53.cpunet arp_examine"
  net-write := commands.index-of "flash write_image erase {/tmp/net.bin} 0x01000000 bin"
  net-verify := commands.index-of "verify_image {/tmp/net.bin} 0x01000000 bin"
  app-write := commands.index-of "flash write_image erase {/tmp/app.bin} 0 bin"
  app-verify := commands.index-of "verify_image {/tmp/app.bin} 0 bin"
  expect (0 < probe < net-write and net-write < net-verify and net-verify < app-write and app-write < app-verify)
  expect-equals ["reset run", "shutdown"] commands[app-verify + 1..]
  expect (commands[net-verify..app-write].contains "nrf53.cpuapp mww 0x50005614 1")
  expect (not (commands.any: (it.contains "recover") or (it.contains "uicr") or (it.contains "erase_all")))
  ordinary := programming-commands app 250
  expect (not (ordinary.any: it.contains "cpunet"))
  expect-equals "{/tmp/a \$x [command].bin}" (tcl-path "/tmp/a \$x [command].bin")
  ["/tmp/a{b", "/tmp/a}b", "/tmp/a\\b", "/tmp/a\nb", "/tmp/a\rb"].do: |path/string|
    expect-throw "Path contains unsupported Tcl characters: $path": programming-commands path 250

test-openocd executable/string -> none:
  tmp := directory.mkdtemp "/tmp/nrf-openocd-test-"
  try:
    config := "$tmp/openocd.cfg"
    file.write-contents """
      proc mark {name args} {
        set record "\$name [join \$args { }]"
        echo \$record
        if {\$record eq \$::failure} {error INJECTED}
      }
      proc adapter {args} {mark ADAPTER {*}\$args}
      proc reset {args} {mark RESET {*}\$args}
      proc nrf53.cpuapp {args} {mark APP {*}\$args}
      proc nrf53.cpunet {args} {mark NET {*}\$args}
      proc targets {args} {mark TARGET {*}\$args}
      proc flash {args} {mark FLASH {*}\$args}
      proc verify_image {args} {mark VERIFY {*}\$args}
      """
        --path=config
    debugger := OpenOcd --executable=executable --config=config
    commands := programming-commands "/unused/app.bin" 250 --network-path="/unused/net.bin"
    log := "$tmp/flash.log"
    failures := [
      "NET arp_examine",
      "FLASH write_image erase /unused/net.bin 0x01000000 bin",
      "VERIFY /unused/net.bin 0x01000000 bin",
      "FLASH write_image erase /unused/app.bin 0 bin",
      "VERIFY /unused/app.bin 0 bin",
    ]
    failures.do: |failure/string|
      expect-throw "OpenOCD failed; see $log":
        debugger.run-batch commands log --variables=["set failure {$failure}"]
      output := (file.read-contents log).to-string
      if not (output.contains "INJECTED"): print output
      expect (output.contains "INJECTED")
      expect (not (output.contains "RESET run"))
    debugger.run-batch commands log --variables=["set failure {}"]
    expect ((file.read-contents log).to-string.contains "RESET run")
  finally:
    directory.rmdir --recursive tmp
