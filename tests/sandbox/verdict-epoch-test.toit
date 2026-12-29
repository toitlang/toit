// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

// Tests the verification epoch of install-time verdicts and lazy post-OTA
// container re-verification (verified/verification-epoch.cmake,
// src/flash_allocation.h, src/primitive_programs_registry.cc):
//
// 1. An untrusted image installed WITH a shipped TCB1 certificate retains its
//    TCB1 block in flash:
//    - Same epoch: runs immediately on the recorded verdict (0 re-verifications).
//    - Different epoch (firmware OTA): lazily re-verifies against its retained
//      TCB1 certificate on start and at boot (surviving the OTA seamlessly!),
//      while refusing to start if the retained TCB1 certificate is corrupted.
// 2. An untrusted image installed WITHOUT a certificate (--no-certificate,
//    host inference):
//    - Same epoch: runs on the recorded verdict.
//    - Different epoch: refused with VERIFICATION_FAILED ("reinstall it") at
//      both start and boot (where other boot containers still run); runs again
//      when the original epoch is restored.
//    - Epoch edited without updating CRC-32 checksum: allocation invalid.

import crypto.crc show Crc
import expect show *
import host.file
import io show LITTLE-ENDIAN
import system
import uuid
import .sandbox-util show *

TARGET ::= "verdict-epoch-target-0123456789"

PROGRAM ::= """
main:
  print "$TARGET"
"""

PAGE-SIZE ::= 4096
HEADER-SIZE ::= 48
CHECKSUM-OFFSET ::= 4
ID-OFFSET ::= 8
SIZE-OFFSET ::= 30
EPOCH-OFFSET ::= 44

main args:
  run := args[0]
  compiler := args[1]
  sdk := compiler[..compiler.size - "/lib/toit/bin/toit.compile".size]
  toit := "$sdk/bin/toit"
  bits := system.BITS-PER-WORD

  with-tmp-directory: | dir |
    cert-image := build-image toit compiler dir "with-cert" bits --certificate
    bare-image := build-image toit compiler dir "bare" bits --no-certificate
    test-ota-reverify-start run dir cert-image
    test-ota-reverify-boot run dir cert-image
    test-bare-start run dir bare-image
    test-bare-boot run dir bare-image
  print "verdict-epoch-test OK"

test-ota-reverify-start run/string dir/string image/string -> none:
  flash := "$dir/ota-start.registry"
  // Also enable TOIT_REQUIRE_CERTIFICATE=1 on start to prove re-verification
  // uses the retained TCB1 certificate (as on embedded devices without inference).
  install-env := {"TOIT_FLASH_REGISTRY_FILE": flash, "TOIT_VERIFY_TIME": "1", "TOIT_REQUIRE_CERTIFICATE": "1"}
  installer := "tests/sandbox/install-verdict-installer.toit"
  baseline := baseline-output run installer install-env "$dir/ota-start-baseline.registry"

  result := run-process ["setarch", "-R", run, installer, "install", image] --environment=install-env --timeout-ms=120_000
  print result.output
  expect (result.output.contains "verified: 1")
  expect (result.output.contains "exit: 0")
  id := (result.output.split "id: ")[1].trim[..36]
  epoch := read-epoch flash id
  other := epoch ^ 0x0100_0001

  start := :
    result = run-process ["setarch", "-R", run, installer, "start", id] --environment=install-env --timeout-ms=60_000
    print result.output
    result.output

  // Same epoch: runs on the recorded verdict without re-verifying.
  output := start.call
  expect-equals [] (new-verifier-lines output baseline)
  expect (output.contains TARGET)
  expect (output.contains "exit: 0")

  // Different epoch (firmware OTA): lazily re-verifies using the retained TCB1
  // block in flash and succeeds!
  write-epoch flash id other
  output = start.call
  expect ((new-verifier-lines output baseline).any: it.starts-with "verifier: accepted (shipped certificate)")
  expect (output.contains TARGET)
  expect (output.contains "exit: 0")

  // Corrupt the retained TCB1 certificate payload in flash (outside the
  // program checksum, so the allocation stays listed): re-verification rejects!
  bytes := file.read-contents flash
  offset := find-header bytes id
  cert-offset := offset + (LITTLE-ENDIAN.uint16 bytes offset + SIZE-OFFSET) * PAGE-SIZE
  // Flip magic byte inside the TCRT header (at cert-offset + 8).
  bytes[cert-offset + 8] ^= 0xff
  file.write-contents bytes --path=flash
  output = start.call
  expect (output.contains "listed: true")
  expect-not (output.contains TARGET)
  expect (output.contains "start failed: VERIFICATION_FAILED")

test-ota-reverify-boot run/string dir/string image/string -> none:
  flash := "$dir/ota-boot.registry"
  environment := {"TOIT_FLASH_REGISTRY_FILE": flash, "TOIT_REQUIRE_CERTIFICATE": "1"}
  installer := "tests/sandbox/boot-refused-installer.toit"
  result := run-process ["setarch", "-R", run, installer, "install", image] --environment=environment --timeout-ms=120_000
  print result.output
  expect-equals 0 result.exit-code
  id := (result.output.split "id: ")[1].trim[..36]
  epoch := read-epoch flash id

  // Boot after an OTA epoch change: untrusted boot container with retained TCB1
  // lazily re-verifies and runs alongside the rest of the boot containers!
  other := epoch ^ 0x8000_0000
  write-epoch flash id other
  result = run-process ["setarch", "-R", run, installer, "app"] --environment=environment --timeout-ms=60_000
  print result.output
  expect (result.output.contains TARGET)
  expect (result.output.contains "boot-refused app ran")
  expect-equals 0 result.exit-code

test-bare-start run/string dir/string image/string -> none:
  flash := "$dir/start.registry"
  environment := {"TOIT_FLASH_REGISTRY_FILE": flash, "TOIT_VERIFY_TIME": "1"}
  installer := "tests/sandbox/install-verdict-installer.toit"
  baseline := baseline-output run installer environment "$dir/start-baseline.registry"
  result := run-process ["setarch", "-R", run, installer, "install", image] --environment=environment --timeout-ms=120_000
  print result.output
  expect (result.output.contains "verified: 1")
  expect (result.output.contains "exit: 0")
  id := (result.output.split "id: ")[1].trim[..36]
  epoch := read-epoch flash id
  other := epoch ^ 0x0100_0001

  start := : | expected-listed/bool |
    result = run-process ["setarch", "-R", run, installer, "start", id] --environment=environment --timeout-ms=60_000
    print result.output
    expect (result.output.contains "listed: $expected-listed")
    result.output

  // Same epoch: runs on recorded verdict.
  output := start.call true
  expect-equals [] (new-verifier-lines output baseline)
  expect (output.contains TARGET)
  expect (output.contains "exit: 0")

  // Different epoch without retained certificate: listed, refused with reason.
  write-epoch flash id other
  output = start.call true
  expect-not (output.contains TARGET)
  expect (output.contains "start failed: VERIFICATION_FAILED")
  expect (output.contains "verdict of verification epoch $(hex other), not $(hex epoch): reinstall it")
  expect-equals [] (new-verifier-lines output baseline)

  // Original epoch restored: runs again.
  write-epoch flash id epoch
  output = start.call true
  expect (output.contains TARGET)
  expect (output.contains "exit: 0")

  // Epoch edited without updating checksum: allocation is invalid.
  bytes := file.read-contents flash
  offset := find-header bytes id
  bytes[offset + EPOCH-OFFSET] ^= 0x01
  file.write-contents bytes --path=flash
  output = start.call false
  expect-not (output.contains TARGET)

test-bare-boot run/string dir/string image/string -> none:
  flash := "$dir/boot.registry"
  environment := {"TOIT_FLASH_REGISTRY_FILE": flash}
  installer := "tests/sandbox/boot-refused-installer.toit"
  result := run-process ["setarch", "-R", run, installer, "install", image] --environment=environment --timeout-ms=120_000
  print result.output
  expect-equals 0 result.exit-code
  id := (result.output.split "id: ")[1].trim[..36]
  epoch := read-epoch flash id

  result = run-process ["setarch", "-R", run, installer, "app"] --environment=environment --timeout-ms=60_000
  print result.output
  expect (result.output.contains TARGET)
  expect (result.output.contains "boot-refused app ran")
  expect-equals 0 result.exit-code

  other := epoch ^ 0x8000_0000
  write-epoch flash id other
  result = run-process ["setarch", "-R", run, installer, "app"] --environment=environment --timeout-ms=60_000
  print result.output
  expect-not (result.output.contains TARGET)
  expect (result.output.contains "VERIFICATION_FAILED")
  expect (result.output.contains "verdict of verification epoch $(hex other), not $(hex epoch)")
  expect (result.output.contains "boot-refused app ran")
  expect-equals 0 result.exit-code

build-image toit/string compiler/string dir/string name/string bits/int --certificate/bool=true -> string:
  write-file "$dir/$(name).toit" PROGRAM
  snapshot := "$dir/$(name).snapshot"
  compile-snapshot compiler "$dir/$(name).toit" snapshot --untrusted
  image := "$dir/$(name).image"
  command := [toit, "tool", "snapshot-to-image", "--untrusted", "--format=binary", "-m$bits", "-o", image, snapshot]
  if not certificate: command.add "--no-certificate"
  result := run-process command
  if result.exit-code != 0: throw "snapshot-to-image failed: $result.output"
  return image

hex value/int -> string:
  return "$(%08x value)"

find-header bytes/ByteArray id/string -> int:
  id-bytes := (uuid.Uuid.parse id).to-byte-array
  for offset := 0; offset + PAGE-SIZE <= bytes.size; offset += PAGE-SIZE:
    if (LITTLE-ENDIAN.uint32 bytes offset) != 0xdeadface: continue
    if bytes[offset + ID-OFFSET..offset + ID-OFFSET + 16] != id-bytes: continue
    return offset
  throw "no allocation for $id"

read-epoch path/string id/string -> int:
  bytes := file.read-contents path
  return LITTLE-ENDIAN.uint32 bytes (find-header bytes id) + EPOCH-OFFSET

write-epoch path/string id/string epoch/int -> none:
  bytes := file.read-contents path
  offset := find-header bytes id
  old := LITTLE-ENDIAN.uint32 bytes offset + EPOCH-OFFSET
  diff := ByteArray 4
  LITTLE-ENDIAN.put-uint32 diff 0 (old ^ epoch)
  size := (LITTLE-ENDIAN.uint16 bytes offset + SIZE-OFFSET) * PAGE-SIZE
  crc := Crc.little-endian 32 --polynomial=0xEDB88320
  crc.add diff
  crc.add (ByteArray size - HEADER-SIZE)
  checksum := LITTLE-ENDIAN.uint32 bytes offset + CHECKSUM-OFFSET
  LITTLE-ENDIAN.put-uint32 bytes offset + CHECKSUM-OFFSET (checksum ^ crc.get-as-int)
  LITTLE-ENDIAN.put-uint32 bytes offset + EPOCH-OFFSET epoch
  file.write-contents bytes --path=path
