// Copyright (C) 2026 Toit contributors.
//
// This library is free software; you can redistribute it and/or
// modify it under the terms of the GNU Lesser General Public
// License as published by the Free Software Foundation; version
// 2.1 only.
//
// This library is distributed in the hope that it will be useful,
// but WITHOUT ANY WARRANTY; without even the implied warranty of
// MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the GNU
// Lesser General Public License for more details.
//
// The license can be found in the file `LICENSE` in the top level
// directory of this repository.

/**
Trusted provider for $SandboxI2cService (experimental).

Enforces per-container (`--gid`) `(bus, address)` allowlists and bounded
  transfer sizes (`MAX-I2C-TRANSFER-BYTES`), preventing untrusted sandboxes
  from probing or accessing unpermitted I2C peripherals.
*/

import i2c
import system.services show ServiceProvider ServiceHandler ServiceResource
import system.api.sandbox-i2c show *

/** Backend handle for an opened I2C device on a bus. */
interface I2cDeviceBackend:
  read size/int -> ByteArray
  write bytes/ByteArray -> none
  read-address address-bytes/ByteArray size/int -> ByteArray
  write-address address-bytes/ByteArray bytes/ByteArray -> none
  close -> none

/** Pluggable I2C hardware provider (physical buses on device, mock in host tests). */
interface I2cHardware:
  open-device bus/int address/int -> I2cDeviceBackend

class PhysicalI2cDevice_ implements I2cDeviceBackend:
  device_/i2c.Device

  constructor .device_:

  read size/int -> ByteArray:
    return device_.read size

  write bytes/ByteArray -> none:
    device_.write bytes

  read-address address-bytes/ByteArray size/int -> ByteArray:
    return device_.read-address address-bytes size

  write-address address-bytes/ByteArray bytes/ByteArray -> none:
    device_.write-address address-bytes bytes

  close -> none:
    device_.close

class PhysicalI2cHardware implements I2cHardware:
  buses_/Map ::= {:}  // Map<int, i2c.Bus>

  add-bus id/int bus/i2c.Bus -> none:
    buses_[id] = bus

  open-device bus-id/int address/int -> I2cDeviceBackend:
    bus := buses_.get bus-id --if-absent=: throw "NOT_FOUND"
    return PhysicalI2cDevice_ ((bus as i2c.Bus).device address)

/** In-memory mock I2C register bank per `(bus, address)` for host tests. */
class MockI2cHardware implements I2cHardware:
  // Map<"bus:addr", Map<int, int>> holding single-byte register values.
  registers_/Map ::= {:}
  last-writes/Map ::= {:}
  open-count/int := 0

  static key_ bus/int address/int -> string:
    return "$bus:$address"

  set-register bus/int address/int reg/int value/int -> none:
    bank := registers_.get (key_ bus address) --init=: {:}
    (bank as Map)[reg] = value & 0xff

  get-register bus/int address/int reg/int -> int:
    bank := registers_.get (key_ bus address)
    if not bank: return 0
    return (bank as Map).get reg --if-absent=: 0

  open-device bus/int address/int -> I2cDeviceBackend:
    open-count++
    return MockI2cDevice_ this bus address

class MockI2cDevice_ implements I2cDeviceBackend:
  hw_/MockI2cHardware
  bus/int
  address/int
  closed/bool := false

  constructor .hw_ .bus .address:

  read size/int -> ByteArray:
    if closed: throw "ALREADY_CLOSED"
    out := ByteArray size
    for i := 0; i < size; i++:
      out[i] = hw_.get-register bus address i
    return out

  write bytes/ByteArray -> none:
    if closed: throw "ALREADY_CLOSED"
    hw_.last-writes[MockI2cHardware.key_ bus address] = bytes.copy
    if bytes.size >= 2:
      reg := bytes[0]
      for i := 1; i < bytes.size; i++:
        hw_.set-register bus address (reg + i - 1) bytes[i]

  read-address address-bytes/ByteArray size/int -> ByteArray:
    if closed: throw "ALREADY_CLOSED"
    reg := address-bytes[0]
    out := ByteArray size
    for i := 0; i < size; i++:
      out[i] = hw_.get-register bus address (reg + i)
    return out

  write-address address-bytes/ByteArray bytes/ByteArray -> none:
    if closed: throw "ALREADY_CLOSED"
    reg := address-bytes[0]
    for i := 0; i < bytes.size; i++:
      hw_.set-register bus address (reg + i) bytes[i]

  close -> none:
    if closed: return
    closed = true
    hw_.open-count--

class I2cDeviceResource_ extends ServiceResource:
  backend_/I2cDeviceBackend? := null

  constructor provider/ServiceProvider client/int .backend_:
    super provider client

  read size/int -> ByteArray:
    if not backend_: throw "ALREADY_CLOSED"
    if size <= 0 or size > MAX-I2C-TRANSFER-BYTES: throw "INVALID_ARGUMENT"
    return backend_.read size

  write bytes/ByteArray -> none:
    if not backend_: throw "ALREADY_CLOSED"
    if bytes.is-empty or bytes.size > MAX-I2C-TRANSFER-BYTES: throw "INVALID_ARGUMENT"
    backend_.write bytes

  read-address address-bytes/ByteArray size/int -> ByteArray:
    if not backend_: throw "ALREADY_CLOSED"
    if address-bytes.is-empty or address-bytes.size > MAX-I2C-ADDRESS-BYTES: throw "INVALID_ARGUMENT"
    if size <= 0 or size > MAX-I2C-TRANSFER-BYTES: throw "INVALID_ARGUMENT"
    return backend_.read-address address-bytes size

  write-address address-bytes/ByteArray bytes/ByteArray -> none:
    if not backend_: throw "ALREADY_CLOSED"
    if address-bytes.is-empty or address-bytes.size > MAX-I2C-ADDRESS-BYTES: throw "INVALID_ARGUMENT"
    if bytes.is-empty or bytes.size > MAX-I2C-TRANSFER-BYTES: throw "INVALID_ARGUMENT"
    backend_.write-address address-bytes bytes

  on-closed -> none:
    backend := backend_
    backend_ = null
    if backend: catch: backend.close

class SandboxI2cProvider extends ServiceProvider implements ServiceHandler:
  hardware_/I2cHardware
  policy-lookup_/Lambda?
  // Map<int, Map<int, Set>> mapping gid -> bus -> allowed 7-bit addresses.
  policies_/Map ::= {:}

  constructor
      --hardware/I2cHardware
      --policies/Map?=null
      --policy-lookup/Lambda?=null:
    hardware_ = hardware
    policy-lookup_ = policy-lookup
    super "system/sandbox-i2c" --major=0 --minor=1
    if policies:
      policies.do: | gid bus-map |
        if gid is not int or bus-map is not Map: throw "INVALID_ARGUMENT"
        policies_[gid] = normalize-bus-map_ (bus-map as Map)
    provides SandboxI2cService.SELECTOR --handler=this

  accepts-untrusted-clients -> bool:
    return true

  /** Sets allowed `bus -> List/Set of 7-bit addresses` for container $gid. */
  set-policy gid/int bus-map/Map -> none:
    policies_[gid] = normalize-bus-map_ bus-map

  clear-policy gid/int -> none:
    policies_.remove gid

  static normalize-bus-map_ raw/Map -> Map:
    out := {:}
    raw.do: | bus-id addrs |
      if bus-id is not int: throw "INVALID_ARGUMENT"
      allowed := {}
      if addrs is List:
        (addrs as List).do: | a |
          if a is not int: throw "INVALID_ARGUMENT"
          allowed.add a
      else if addrs is Set:
        (addrs as Set).do: | a |
          if a is not int: throw "INVALID_ARGUMENT"
          allowed.add a
      else:
        throw "INVALID_ARGUMENT"
      out[bus-id] = allowed
    return out

  check-allowed_ gid/int bus/int address/int -> none:
    // Reject reserved 7-bit I2C addresses (general call, high-speed, 10-bit prefix).
    if not 0x08 <= address <= 0x77: throw "INVALID_ARGUMENT"
    bus-map/Map? := null
    if policies_.contains gid:
      bus-map = policies_[gid]
    else if policy-lookup_:
      looked := policy-lookup_.call gid
      if looked is Map: bus-map = normalize-bus-map_ (looked as Map)
    if not bus-map or not bus-map.contains bus: throw "PERMISSION_DENIED"
    allowed/Set := bus-map[bus]
    if not allowed.contains address: throw "PERMISSION_DENIED"

  device-resource_ client/int handle/any -> I2cDeviceResource_:
    if handle is not int: throw "WRONG_OBJECT_TYPE"
    res := resource client (handle as int)
    if res is not I2cDeviceResource_: throw "INVALID_ARGUMENT"
    return res as I2cDeviceResource_

  handle index/int arguments/any --gid/int --client/int -> any:
    if index == SandboxI2cService.OPEN-INDEX:
      if arguments is not List or arguments.size != 2: throw "WRONG_OBJECT_TYPE"
      bus := arguments[0]
      address := arguments[1]
      if bus is not int or address is not int: throw "WRONG_OBJECT_TYPE"
      check-allowed_ gid (bus as int) (address as int)
      backend := hardware_.open-device (bus as int) (address as int)
      res/I2cDeviceResource_? := null
      try:
        res = I2cDeviceResource_ this client backend
        return res.serialize-for-rpc
      finally: | is-exception _ |
        if is-exception:
          if res:
            res.close
          else:
            catch: backend.close
    if index == SandboxI2cService.READ-INDEX:
      if arguments is not List or arguments.size != 2 or arguments[1] is not int:
        throw "WRONG_OBJECT_TYPE"
      return (device-resource_ client arguments[0]).read (arguments[1] as int)
    if index == SandboxI2cService.WRITE-INDEX:
      if arguments is not List or arguments.size != 2 or arguments[1] is not ByteArray:
        throw "WRONG_OBJECT_TYPE"
      (device-resource_ client arguments[0]).write (arguments[1] as ByteArray)
      return null
    if index == SandboxI2cService.READ-ADDRESS-INDEX:
      if arguments is not List or arguments.size != 3
          or arguments[1] is not ByteArray or arguments[2] is not int:
        throw "WRONG_OBJECT_TYPE"
      addr-bytes := arguments[1] as ByteArray
      size := arguments[2] as int
      return (device-resource_ client arguments[0]).read-address addr-bytes size
    if index == SandboxI2cService.WRITE-ADDRESS-INDEX:
      if arguments is not List or arguments.size != 3
          or arguments[1] is not ByteArray or arguments[2] is not ByteArray:
        throw "WRONG_OBJECT_TYPE"
      addr-bytes := arguments[1] as ByteArray
      data-bytes := arguments[2] as ByteArray
      (device-resource_ client arguments[0]).write-address addr-bytes data-bytes
      return null
    throw "INVALID_ARGUMENT"
