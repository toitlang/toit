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
Trusted provider for $SandboxGpioService (experimental).

Enforces per-container (`--gid`) GPIO pin allowlists, read/write permissions,
  and exclusive pin ownership. Releases physical pins automatically when a
  sandbox closes its pin resource, disconnects, or terminates.
*/

import gpio
import system.services show ServiceProvider ServiceHandler ServiceResource
import system.api.sandbox-gpio show *

/** Permissions granted to a container for one GPIO pin. */
class PinGrant:
  read/bool
  write/bool

  constructor --.read/bool=false --.write/bool=false:

  static input -> PinGrant:
    return PinGrant --read=true --write=false

  static output -> PinGrant:
    return PinGrant --read=false --write=true

  static read-write -> PinGrant:
    return PinGrant --read=true --write=true

  static from-mode mode/string -> PinGrant:
    if mode == "r" or mode == "in" or mode == "input": return input
    if mode == "w" or mode == "out" or mode == "output": return output
    if mode == "rw" or mode == "inout" or mode == "read-write": return read-write
    throw "INVALID_ARGUMENT"

/** Backend handle for a single opened GPIO pin. */
interface GpioPinBackend:
  get -> int
  set value/int -> none
  configure --input/bool --output/bool --pull-up/bool --pull-down/bool --open-drain/bool --value/int? -> none
  close -> none

/** Pluggable GPIO hardware provider (physical on device, mock in host tests). */
interface GpioHardware:
  open-pin num/int --input/bool --output/bool --pull-up/bool --pull-down/bool --open-drain/bool --value/int? -> GpioPinBackend

class PhysicalGpioPin_ implements GpioPinBackend:
  pin_/gpio.Pin

  constructor .pin_:

  get -> int:
    return pin_.get

  set value/int -> none:
    pin_.set value

  configure --input/bool --output/bool --pull-up/bool --pull-down/bool --open-drain/bool --value/int? -> none:
    pin_.configure
        --input=input
        --output=output
        --pull-up=pull-up
        --pull-down=pull-down
        --open-drain=open-drain
        --value=value

  close -> none:
    pin_.close

class PhysicalGpioHardware implements GpioHardware:
  open-pin num/int --input/bool --output/bool --pull-up/bool --pull-down/bool --open-drain/bool --value/int? -> GpioPinBackend:
    v := value == null ? 0 : value
    pin := output
        ? gpio.Pin num --output --input=input --pull-up=pull-up --pull-down=pull-down --open-drain=open-drain --value=v
        : gpio.Pin num --input --pull-up=pull-up --pull-down=pull-down --open-drain=open-drain --value=v
    return PhysicalGpioPin_ pin

/** In-memory GPIO hardware for host tests and simulation. */
class MockGpioHardware implements GpioHardware:
  levels/Map ::= {:}     // Map<int, int>
  open-pins/Map ::= {:}  // Map<int, MockGpioPin_>

  set-external-level num/int value/int -> none:
    levels[num] = value == 0 ? 0 : 1

  level-of num/int -> int:
    return levels.get num --if-absent=: 0

  is-open num/int -> bool:
    return open-pins.contains num

  open-pin num/int --input/bool --output/bool --pull-up/bool --pull-down/bool --open-drain/bool --value/int? -> GpioPinBackend:
    if open-pins.contains num: throw "ALREADY_IN_USE"
    if output and value != null:
      levels[num] = value == 0 ? 0 : 1
    else if not levels.contains num:
      levels[num] = pull-up ? 1 : 0
    pin := MockGpioPin_ this num --input=input --output=output --pull-up=pull-up --pull-down=pull-down --open-drain=open-drain
    open-pins[num] = pin
    return pin

class MockGpioPin_ implements GpioPinBackend:
  hw_/MockGpioHardware
  num/int
  input/bool := false
  output/bool := false
  pull-up/bool := false
  pull-down/bool := false
  open-drain/bool := false
  closed/bool := false

  constructor .hw_ .num --.input --.output --.pull-up --.pull-down --.open-drain:

  get -> int:
    if closed: throw "ALREADY_CLOSED"
    return hw_.level-of num

  set value/int -> none:
    if closed: throw "ALREADY_CLOSED"
    hw_.levels[num] = value == 0 ? 0 : 1

  configure --input/bool --output/bool --pull-up/bool --pull-down/bool --open-drain/bool --value/int? -> none:
    if closed: throw "ALREADY_CLOSED"
    this.input = input
    this.output = output
    this.pull-up = pull-up
    this.pull-down = pull-down
    this.open-drain = open-drain
    if output and value != null:
      hw_.levels[num] = value == 0 ? 0 : 1

  close -> none:
    if closed: return
    closed = true
    hw_.open-pins.remove num

class GpioPinResource_ extends ServiceResource:
  provider_/SandboxGpioProvider
  num/int
  grant/PinGrant
  backend_/GpioPinBackend? := null
  input_/bool := false
  output_/bool := false

  constructor .provider_ client/int .num .grant .backend_ --input/bool --output/bool:
    input_ = input
    output_ = output
    super provider_ client

  get -> int:
    if not backend_: throw "ALREADY_CLOSED"
    if not grant.read or not input_: throw "PERMISSION_DENIED"
    return backend_.get

  set value/int -> none:
    if not backend_: throw "ALREADY_CLOSED"
    if not grant.write or not output_: throw "PERMISSION_DENIED"
    if value != 0 and value != 1: throw "INVALID_ARGUMENT"
    backend_.set value

  configure --input/bool --output/bool --pull-up/bool --pull-down/bool --open-drain/bool --value/int? -> none:
    if not backend_: throw "ALREADY_CLOSED"
    if input and not grant.read: throw "PERMISSION_DENIED"
    if output and not grant.write: throw "PERMISSION_DENIED"
    if value != null and value != 0 and value != 1: throw "INVALID_ARGUMENT"
    backend_.configure
        --input=input
        --output=output
        --pull-up=pull-up
        --pull-down=pull-down
        --open-drain=open-drain
        --value=value
    input_ = input
    output_ = output

  on-closed -> none:
    backend := backend_
    backend_ = null
    if backend:
      catch: backend.close
      provider_.release-pin_ num this

class SandboxGpioProvider extends ServiceProvider implements ServiceHandler:
  hardware_/GpioHardware
  policy-lookup_/Lambda?
  policies_/Map ::= {:}      // Map<int, Map<int, PinGrant>>
  active-pins_/Map ::= {:}   // Map<int, GpioPinResource_>

  constructor
      --hardware/GpioHardware=(PhysicalGpioHardware)
      --policies/Map?=null
      --policy-lookup/Lambda?=null:
    hardware_ = hardware
    policy-lookup_ = policy-lookup
    super "system/sandbox-gpio" --major=0 --minor=1
    if policies:
      policies.do: | gid grants |
        if gid is not int or grants is not Map: throw "INVALID_ARGUMENT"
        policies_[gid] = grants
    provides SandboxGpioService.SELECTOR --handler=this

  accepts-untrusted-clients -> bool:
    return true

  /** Sets or replaces the pin grant map (`Map<int, PinGrant>`) for container $gid. */
  set-policy gid/int grants/Map -> none:
    policies_[gid] = grants

  clear-policy gid/int -> none:
    policies_.remove gid

  grant-for_ gid/int pin/int -> PinGrant:
    grants/Map? := null
    if policies_.contains gid:
      grants = policies_[gid]
    else if policy-lookup_:
      looked := policy-lookup_.call gid
      if looked is Map: grants = looked as Map
    if not grants or not grants.contains pin: throw "PERMISSION_DENIED"
    entry := grants[pin]
    if entry is PinGrant: return entry as PinGrant
    if entry is string: return PinGrant.from-mode (entry as string)
    throw "INVALID_ARGUMENT"

  release-pin_ num/int res/GpioPinResource_ -> none:
    if (active-pins_.get num) == res:
      active-pins_.remove num

  pin-resource_ client/int handle/any -> GpioPinResource_:
    if handle is not int: throw "WRONG_OBJECT_TYPE"
    res := resource client (handle as int)
    if res is not GpioPinResource_: throw "INVALID_ARGUMENT"
    return res as GpioPinResource_

  handle index/int arguments/any --gid/int --client/int -> any:
    if index == SandboxGpioService.OPEN-INDEX:
      if arguments is not List or arguments.size != 7: throw "WRONG_OBJECT_TYPE"
      num := arguments[0]
      input := arguments[1]
      output := arguments[2]
      pull-up := arguments[3]
      pull-down := arguments[4]
      open-drain := arguments[5]
      value := arguments[6]
      if num is not int or input is not bool or output is not bool
          or pull-up is not bool or pull-down is not bool or open-drain is not bool
          or (value != null and value is not int):
        throw "WRONG_OBJECT_TYPE"
      if (num as int) < 0: throw "INVALID_ARGUMENT"
      if value != null and value != 0 and value != 1: throw "INVALID_ARGUMENT"
      in-b/bool := input as bool
      out-b/bool := output as bool
      pu-b/bool := pull-up as bool
      pd-b/bool := pull-down as bool
      od-b/bool := open-drain as bool
      val/int? := value == null ? null : (value as int)
      grant := grant-for_ gid (num as int)
      if in-b and not grant.read: throw "PERMISSION_DENIED"
      if out-b and not grant.write: throw "PERMISSION_DENIED"
      if active-pins_.contains num: throw "ALREADY_IN_USE"
      backend := hardware_.open-pin (num as int)
          --input=in-b
          --output=out-b
          --pull-up=pu-b
          --pull-down=pd-b
          --open-drain=od-b
          --value=val
      res/GpioPinResource_? := null
      try:
        res = GpioPinResource_ this client (num as int) grant backend
            --input=in-b
            --output=out-b
        active-pins_[num] = res
        return res.serialize-for-rpc
      finally: | is-exception _ |
        if is-exception:
          if res:
            res.close
          else:
            catch: backend.close
    if index == SandboxGpioService.GET-INDEX:
      return (pin-resource_ client arguments).get
    if index == SandboxGpioService.SET-INDEX:
      if arguments is not List or arguments.size != 2 or arguments[1] is not int:
        throw "WRONG_OBJECT_TYPE"
      (pin-resource_ client arguments[0]).set (arguments[1] as int)
      return null
    if index == SandboxGpioService.CONFIGURE-INDEX:
      if arguments is not List or arguments.size != 7: throw "WRONG_OBJECT_TYPE"
      input := arguments[1]
      output := arguments[2]
      pull-up := arguments[3]
      pull-down := arguments[4]
      open-drain := arguments[5]
      value := arguments[6]
      if input is not bool or output is not bool or pull-up is not bool
          or pull-down is not bool or open-drain is not bool
          or (value != null and value is not int):
        throw "WRONG_OBJECT_TYPE"
      val/int? := value == null ? null : (value as int)
      (pin-resource_ client arguments[0]).configure
          --input=(input as bool)
          --output=(output as bool)
          --pull-up=(pull-up as bool)
          --pull-down=(pull-down as bool)
          --open-drain=(open-drain as bool)
          --value=val
      return null
    throw "INVALID_ARGUMENT"
