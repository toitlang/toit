// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by an MIT-style license that can be
// found in the lib/LICENSE file.

/**
Capability-scoped I2C service for sandboxed containers (experimental).

A sandboxed container cannot open raw I2C buses or probe arbitrary addresses.
  This service is provided by a trusted container (`services/sandbox_i2c/`)
  that grants `(bus, address)` pairs to images (by image id; the provider
  maps the VM-reported `--gid` of a call to the caller's image through the
  system process) and bounds transfer sizes and open devices, exposing only
  explicitly granted I2C devices to each sandbox.
*/

import system.services show ServiceSelector ServiceClient

/** Maximum bytes per single I2C read or write transfer. */
MAX-I2C-TRANSFER-BYTES ::= 256
/** Maximum register/sub-address prefix length in bytes. */
MAX-I2C-ADDRESS-BYTES ::= 4

interface SandboxI2cService:
  static SELECTOR ::= ServiceSelector
      --uuid="e2c4a3f7-0b5d-4f88-cd64-8a9b0c1d2e05"
      --major=0
      --minor=1

  open-device bus/int address/int -> int
  static OPEN-INDEX ::= 0

  read handle/int size/int -> ByteArray
  static READ-INDEX ::= 1

  write handle/int bytes/ByteArray -> none
  static WRITE-INDEX ::= 2

  read-address handle/int address-bytes/ByteArray size/int -> ByteArray
  static READ-ADDRESS-INDEX ::= 3

  write-address handle/int address-bytes/ByteArray bytes/ByteArray -> none
  static WRITE-ADDRESS-INDEX ::= 4

open-sandbox-i2c --timeout/Duration=(Duration --ms=100) -> SandboxI2cClient:
  deadline := Time.monotonic-us + timeout.in-us
  while true:
    remaining := deadline - Time.monotonic-us
    client := SandboxI2cClient
    exception := catch --unwind=(: remaining <= 0 or (it != "NO_SUCH_PROCESS" and it != "Cannot disambiguate")):
      return client.open --timeout=(Duration --us=(max 0 remaining)) --if-absent=:
        throw "Sandbox I2C unavailable"
    sleep --ms=20

class SandboxI2cClient extends ServiceClient implements SandboxI2cService:
  static SELECTOR ::= SandboxI2cService.SELECTOR

  constructor selector/ServiceSelector=SELECTOR:
    assert: selector.matches SELECTOR
    super selector

  open-device bus/int address/int -> int:
    return invoke_ SandboxI2cService.OPEN-INDEX [bus, address]

  read handle/int size/int -> ByteArray:
    return invoke_ SandboxI2cService.READ-INDEX [handle, size]

  write handle/int bytes/ByteArray -> none:
    invoke_ SandboxI2cService.WRITE-INDEX [handle, bytes.copy]

  read-address handle/int address-bytes/ByteArray size/int -> ByteArray:
    return invoke_ SandboxI2cService.READ-ADDRESS-INDEX [handle, address-bytes.copy, size]

  write-address handle/int address-bytes/ByteArray bytes/ByteArray -> none:
    invoke_ SandboxI2cService.WRITE-ADDRESS-INDEX [handle, address-bytes.copy, bytes.copy]
