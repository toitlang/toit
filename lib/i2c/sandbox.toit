// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by an MIT-style license that can be
// found in the lib/LICENSE file.

/**
Capability-scoped I2C devices for sandboxed containers (experimental).

`SandboxI2cDevice` implements $serial.Device (including $serial.Registers),
  so standard Toit I2C sensor drivers work unmodified inside untrusted
  containers when granted `(bus, address)` access by `services/sandbox_i2c/`.

```
import i2c.sandbox as i2c-sandbox

main:
  dev := i2c-sandbox.open-device 0x76 --bus=0
  try:
    chip-id := dev.registers.read-u8 0xD0
  finally:
    dev.close
```
*/

import io
import serial
import system.api.sandbox-i2c show *
import system.services show ServiceResourceProxy

/** Opens a reusable session to $SandboxI2cService. */
open --timeout/Duration=(Duration --ms=100) -> SandboxI2cSession:
  return SandboxI2cSession.internal_ (open-sandbox-i2c --timeout=timeout)

/**
Opens I2C device at 7-bit $address on $bus and returns a $SandboxI2cDevice
  that owns its service session and closes it on $SandboxI2cDevice.close.
*/
open-device address/int --bus/int=0 --timeout/Duration=(Duration --ms=100) -> SandboxI2cDevice:
  client := open-sandbox-i2c --timeout=timeout
  try:
    handle := client.open-device bus address
    return SandboxI2cDevice.internal_ client handle bus address --owns-client=true
  finally: | is-exception _ |
    if is-exception: client.close

class SandboxI2cSession:
  client_/SandboxI2cClient

  constructor.internal_ .client_:

  device address/int --bus/int=0 -> SandboxI2cDevice:
    handle := client_.open-device bus address
    return SandboxI2cDevice.internal_ client_ handle bus address --owns-client=false

  close -> none:
    client_.close

/** A $serial.Device proxied through $SandboxI2cService. */
class SandboxI2cDevice extends ServiceResourceProxy implements serial.Device:
  bus/int
  address/int
  owns-client_/bool

  constructor.internal_ client/SandboxI2cClient handle/int .bus .address --owns-client/bool:
    owns-client_ = owns-client
    super client handle

  i2c-client_ -> SandboxI2cClient:
    return client_ as SandboxI2cClient

  registers --byte-size/int=1 --byte-order/io.ByteOrder=io.BIG-ENDIAN -> serial.Registers:
    return SandboxI2cRegisters_ this --byte-size=byte-size --byte-order=byte-order

  read amount/int -> ByteArray:
    if is-closed: throw "ALREADY_CLOSED"
    return i2c-client_.read handle_ amount

  write bytes/ByteArray -> none:
    if is-closed: throw "ALREADY_CLOSED"
    i2c-client_.write handle_ bytes

  read-address address-bytes/ByteArray amount/int -> ByteArray:
    if is-closed: throw "ALREADY_CLOSED"
    return i2c-client_.read-address handle_ address-bytes amount

  write-address address-bytes/ByteArray bytes/ByteArray -> none:
    if is-closed: throw "ALREADY_CLOSED"
    i2c-client_.write-address handle_ address-bytes bytes

  close -> none:
    super
    if owns-client_: client_.close

class SandboxI2cRegisters_ extends serial.Registers:
  device_/SandboxI2cDevice ::= ?

  constructor .device_ --byte-size/int=1 --byte-order/io.ByteOrder=io.BIG-ENDIAN:
    super --byte-size=byte-size --byte-order=byte-order

  read-bytes reg/int count/int -> ByteArray:
    register-size := byte-size_
    if not 0 <= reg < (1 << (register-size * 8)): throw "OUT_OF_RANGE"
    addr := ByteArray register-size
    byte-order_.put-uint addr register-size 0 reg
    return device_.read-address addr count

  write-bytes reg/int bytes/ByteArray -> none:
    register-size := byte-size_
    if not 0 <= reg < (1 << (register-size * 8)): throw "OUT_OF_RANGE"
    addr := ByteArray register-size
    byte-order_.put-uint addr register-size 0 reg
    device_.write-address addr bytes

  write-bytes_ bytes/ByteArray -> none:
    device_.write bytes
