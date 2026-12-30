// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

// Tests the verification epoch of install-time verdicts and lazy post-OTA
// container re-verification (verified/verification-epoch.cmake,
// src/flash_allocation.h, src/primitive_programs_registry.cc):
//
// 1. An untrusted image installed WITH a shipped TCB1 certificate keeps its
//    TCB1 block in flash, with an erased verdict log at its end:
//    - Same epoch: runs on the recorded verdict (no verification).
//    - Different epoch (a firmware update): verified again with the kept
//      certificate at the first start, which records the verdict in the log
//      (one record); later starts and boots take the record and do not
//      verify again. A record cut short is skipped (verified again, the
//      next slot used); a record of another firmware's epoch is not taken.
//      Once recorded, the certificate is no longer read; without a record,
//      a corrupted certificate refuses the start.
//    - An image whose log is not erased when it is installed (padding of an
//      older toolchain, or anything else) gets no log: it is verified again
//      at every start, and nothing is written into its block.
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
    test-no-log run dir (without-log dir cert-image bits)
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

  // The log is there and empty.
  expect-equals [] (log-records flash id)

  // Different epoch (a firmware update): verified again with the kept
  // certificate, and the verdict recorded in the log.
  write-epoch flash id other
  output = start.call
  expect ((new-verifier-lines output baseline).any: it.starts-with "verifier: accepted (shipped certificate)")
  expect (output.contains "verified again with its certificate; verdict recorded")
  expect (output.contains TARGET)
  expect (output.contains "exit: 0")
  checksum := read-checksum flash id
  expect-equals [record epoch checksum] (log-records flash id)

  // The next start (a new VM, as after a reboot) takes the record.
  output = start.call
  expect-equals [] (new-verifier-lines output baseline)
  expect-not (output.contains "verified again")
  expect (output.contains TARGET)
  expect-equals [record epoch checksum] (log-records flash id)

  // A record whose write was cut short (a bit of its third word not
  // cleared): no record. Verified again, recorded in the next slot.
  torn := record epoch checksum
  torn[2] |= ~checksum & 0xffff_ffff & -(~checksum & 0xffff_ffff)
  write-record flash id 0 torn
  output = start.call
  expect ((new-verifier-lines output baseline).any: it.starts-with "verifier: accepted (shipped certificate)")
  expect (output.contains "verdict recorded")
  expect-equals [torn, record epoch checksum] (log-records flash id)
  output = start.call
  expect-equals [] (new-verifier-lines output baseline)

  // A record of another firmware's epoch is not this firmware's verdict.
  write-record flash id 1 (record (epoch ^ 1) checksum)
  output = start.call
  expect ((new-verifier-lines output baseline).any: it.starts-with "verifier: accepted (shipped certificate)")
  expect-equals [torn, record (epoch ^ 1) checksum, record epoch checksum] (log-records flash id)
  output = start.call
  expect-equals [] (new-verifier-lines output baseline)

  // Once recorded, the certificate is not read again: corrupting it (it is
  // outside the program's checksum, so the allocation stays listed) changes
  // nothing.
  bytes := file.read-contents flash
  offset := find-header bytes id
  cert-offset := offset + (LITTLE-ENDIAN.uint16 bytes offset + SIZE-OFFSET) * PAGE-SIZE
  bytes[cert-offset + 8] ^= 0xff
  file.write-contents bytes --path=flash
  output = start.call
  expect-equals [] (new-verifier-lines output baseline)
  expect (output.contains TARGET)

  // Without this epoch's record, the corrupted certificate refuses the start.
  write-record flash id 2 (record (epoch ^ 2) checksum)
  output = start.call
  expect (output.contains "listed: true")
  expect-not (output.contains TARGET)
  expect (output.contains "start failed: VERIFICATION_FAILED")

  // A rejection is remembered for the boot: three start attempts in one VM
  // verify once.
  result = run-process ["setarch", "-R", run, installer, "start", id, "3"] --environment=install-env --timeout-ms=60_000
  print result.output
  rejections := (new-verifier-lines result.output baseline).filter: it.starts-with "verifier: rejected"
  expect-equals 1 rejections.size
  expect-equals 3 ((result.output.split "start failed: VERIFICATION_FAILED").size - 1)
  expect (result.output.contains "re-verification failed in this boot")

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
  expect (result.output.contains "verdict recorded")
  expect (result.output.contains "boot-refused app ran")
  expect-equals 0 result.exit-code

  // The next boot takes the recorded verdict.
  result = run-process ["setarch", "-R", run, installer, "app"] --environment=environment --timeout-ms=60_000
  print result.output
  expect (result.output.contains TARGET)
  expect-not (result.output.contains "verified again")
  expect (result.output.contains "boot-refused app ran")
  expect-equals 0 result.exit-code

/**
An image whose certificate block's log is not erased when it is installed:
  the VM gives it no log (flags bit 4 clear), verifies it again at every
  start after a firmware update, and writes nothing into its block.
*/
test-no-log run/string dir/string image/string -> none:
  flash := "$dir/no-log.registry"
  environment := {"TOIT_FLASH_REGISTRY_FILE": flash, "TOIT_VERIFY_TIME": "1"}
  installer := "tests/sandbox/install-verdict-installer.toit"
  baseline := baseline-output run installer environment "$dir/no-log-baseline.registry"
  result := run-process ["setarch", "-R", run, installer, "install", image] --environment=environment --timeout-ms=120_000
  print result.output
  expect (result.output.contains "verified: 1")
  id := (result.output.split "id: ")[1].trim[..36]
  bytes := file.read-contents flash
  offset := find-header bytes id
  flags := bytes[offset + 24]
  expect-not-equals 0 (flags & (1 << 5))
  expect-equals 0 (flags & (1 << 4))
  epoch := read-epoch flash id
  write-epoch flash id (epoch ^ 0x0100_0001)
  before := file.read-contents flash
  2.repeat:
    result = run-process ["setarch", "-R", run, installer, "start", id] --environment=environment --timeout-ms=60_000
    print result.output
    expect ((new-verifier-lines result.output baseline).any: it.starts-with "verifier: accepted (shipped certificate)")
    expect (result.output.contains "not recorded (the image has no verdict log)")
    expect (result.output.contains TARGET)
  expect-equals before (file.read-contents flash)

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

read-checksum path/string id/string -> int:
  bytes := file.read-contents path
  return LITTLE-ENDIAN.uint32 bytes (find-header bytes id) + CHECKSUM-OFFSET

/** A record of the verdict log (src/flash_allocation.h, VERDICT_RECORD_SIZE). */
record epoch/int checksum/int -> List:
  return [epoch, ~epoch & 0xffff_ffff, checksum, ~checksum & 0xffff_ffff]

/**
The offset in the flash file of the verdict log of the allocation $id (it
  has no assets): from the first 16-byte boundary after its certificate.
*/
log-start bytes/ByteArray id/string -> int:
  offset := find-header bytes id
  block := offset + (LITTLE-ENDIAN.uint16 bytes offset + SIZE-OFFSET) * PAGE-SIZE
  expect-equals 0x3142_4354 (LITTLE-ENDIAN.uint32 bytes block)
  length := LITTLE-ENDIAN.uint32 bytes block + 4
  return block + ((8 + length + 15) & -16)

/** The records in the log of $id up to its first free slot. */
log-records path/string id/string -> List:
  bytes := file.read-contents path
  result := []
  slot := log-start bytes id
  while true:
    words := List 4: LITTLE-ENDIAN.uint32 bytes slot + it * 4
    if (words.every: it == 0xffff_ffff): return result
    result.add words
    slot += 16

/** Writes $words into slot $index of the log of $id. */
write-record path/string id/string index/int words/List -> none:
  bytes := file.read-contents path
  slot := (log-start bytes id) + index * 16
  words.size.repeat: LITTLE-ENDIAN.put-uint32 bytes slot + it * 4 words[it]
  file.write-contents bytes --path=path

/**
A copy of the image file $image (binary, words of $bits) whose certificate
  block has a byte of its log cleared, as an image whose padding is not
  erased. The block's bytes come in chunks of `bits * bits / 8` bytes, each
  after a relocation word of zero (tools/snapshot_to_image.toit,
  write-unrelocated).
*/
without-log dir/string image/string bits/int -> string:
  bytes := file.read-contents image
  word-size := bits / 8
  chunk := word-size * 8 * word-size
  marker := #[0x54, 0x43, 0x42, 0x31]
  start := -1
  for i := word-size; i + 8 <= bytes.size; i++:
    if bytes[i..i + 4] == marker and (bytes[i - word-size..i].every: it == 0):
      start = i
      break
  expect start >= 0
  length := LITTLE-ENDIAN.uint32 bytes start + 4
  log := (8 + length + 15) & -16
  // The block's data byte at [log], past the relocation words.
  at := start + (log / chunk) * (chunk + word-size) + log % chunk
  expect-equals 0xff bytes[at]
  bytes[at] = 0
  // The changed padding is part of the content id (fix/service-identity).
  bytes = with-content-id bytes
  path := "$dir/without-log.image"
  file.write-contents bytes --path=path
  return path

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
