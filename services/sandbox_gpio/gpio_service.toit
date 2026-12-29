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

Grants pins to images: the policies map the id of an image (see
  `ContainerIdentity` in the system.containers library) to its pins. The
  provider learns the group id of every request from the VM and asks the
  system process for the image of that group; a group id is a per-boot
  counter in load order, so it can't name a container in a configuration.

Every operation and every configuration is checked against the current
  grant: input needs read, output needs write, a pull-up, a pull-down or
  open drain each need their own permission. Pins are owned exclusively. A
  pin is released when its client closes it, closes the session or ends,
  and when the grant of its image no longer allows how it is configured
  (see $SandboxGpioProvider.set-policy): disabled, without pulls, high
  impedance, unless its grant names another release state (see
  $PinGrant.release).
*/

import gpio
import uuid
import system.containers show ContainerIdentity ContainerIdentityCache
import system.services show ServiceProvider ServiceHandler ServiceResource
import system.api.sandbox-gpio show *

/**
Permissions granted to an image for one GPIO pin.

A mode string (see $from-mode) names them: "r" (or "in", "input"), "w"
  ("out", "output") or "rw" ("inout", "read-write"), optionally followed
  by ",pull-up", ",pull-down", ",pull" (both) and ",open-drain", and by
  the $release state: ",release=floating" (the default), ",release=low",
  ",release=high", ",release=pull-down" or ",release=pull-up".
*/
class PinGrant:
  static RELEASE-STATES ::= ["floating", "low", "high", "pull-down", "pull-up"]

  read/bool
  write/bool
  pull-up/bool
  pull-down/bool
  open-drain/bool
  /**
  The state the provider leaves the pin in when it is released (closed by
    its client, revoked, or its client ended): "floating" (disabled, no
    pulls, high impedance), "low" or "high" (driven), "pull-down" or
    "pull-up" (an input with that pull). The provider holds a pin in a
    state other than "floating" until the pin is opened again or the
    provider ends. For a pin that drives a load whose board has no pull
    resistor, "floating" may not be safe.
  */
  release/string

  constructor --.read/bool=false --.write/bool=false
      --.pull-up/bool=false --.pull-down/bool=false --.open-drain/bool=false
      --.release/string="floating":
    if not RELEASE-STATES.contains release: throw "INVALID_ARGUMENT"

  static input -> PinGrant:
    return PinGrant --read=true --write=false

  static output -> PinGrant:
    return PinGrant --read=false --write=true

  static read-write -> PinGrant:
    return PinGrant --read=true --write=true

  static from-mode mode/string -> PinGrant:
    parts := mode.split ","
    base := parts[0].trim
    read := false
    write := false
    if base == "r" or base == "in" or base == "input":
      read = true
    else if base == "w" or base == "out" or base == "output":
      write = true
    else if base == "rw" or base == "inout" or base == "read-write":
      read = write = true
    else:
      throw "INVALID_ARGUMENT"
    pull-up := false
    pull-down := false
    open-drain := false
    release := "floating"
    parts[1..].do: | raw/string |
      part := raw.trim
      if part.starts-with "release=":
        release = part["release=".size..]
        if not RELEASE-STATES.contains release: throw "INVALID_ARGUMENT"
      else if part == "pull-up": pull-up = true
      else if part == "pull-down": pull-down = true
      else if part == "pull": pull-up = pull-down = true
      else if part == "open-drain": open-drain = true
      else: throw "INVALID_ARGUMENT"
    return PinGrant
        --read=read
        --write=write
        --pull-up=pull-up
        --pull-down=pull-down
        --open-drain=open-drain
        --release=release

  /**
  Throws PERMISSION_DENIED unless this grant allows the configuration.
  */
  check --input/bool --output/bool --pull-up/bool --pull-down/bool --open-drain/bool -> none:
    if input and not read: throw "PERMISSION_DENIED"
    if output and not write: throw "PERMISSION_DENIED"
    if pull-up and not this.pull-up: throw "PERMISSION_DENIED"
    if pull-down and not this.pull-down: throw "PERMISSION_DENIED"
    if open-drain and not this.open-drain: throw "PERMISSION_DENIED"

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
  // The image whose grant allows the pin.
  identity/ContainerIdentity
  backend_/GpioPinBackend? := null
  // How the pin is configured.
  input_/bool := false
  output_/bool := false
  pull-up_/bool := false
  pull-down_/bool := false
  open-drain_/bool := false
  // The release state of the last grant that allowed the pin.
  release_/string := "floating"

  constructor .provider_ client/int .num .identity .backend_
      --input/bool
      --output/bool
      --pull-up/bool
      --pull-down/bool
      --open-drain/bool
      --release/string:
    release_ = release
    input_ = input
    output_ = output
    pull-up_ = pull-up
    pull-down_ = pull-down
    open-drain_ = open-drain
    super provider_ client

  /**
  The current grant of the pin's image; closes the pin and throws
    PERMISSION_DENIED if it no longer allows how the pin is configured
    (direction, pulls, open drain).
  */
  grant_ -> PinGrant:
    if not backend_: throw "ALREADY_CLOSED"
    grant := provider_.current-grant_ identity num
    if not allowed-by grant:
      close
      throw "PERMISSION_DENIED"
    release_ = grant.release
    return grant

  get -> int:
    grant := grant_
    if not input_: throw "PERMISSION_DENIED"
    return backend_.get

  set value/int -> none:
    grant := grant_
    if not output_: throw "PERMISSION_DENIED"
    if value != 0 and value != 1: throw "INVALID_ARGUMENT"
    backend_.set value

  configure --input/bool --output/bool --pull-up/bool --pull-down/bool --open-drain/bool --value/int? -> none:
    grant := grant_
    grant.check
        --input=input
        --output=output
        --pull-up=pull-up
        --pull-down=pull-down
        --open-drain=open-drain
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
    pull-up_ = pull-up
    pull-down_ = pull-down
    open-drain_ = open-drain

  /** Whether $grant allows how the pin is configured. */
  allowed-by grant/PinGrant? -> bool:
    if not grant: return false
    if input_ and not grant.read: return false
    if output_ and not grant.write: return false
    if pull-up_ and not grant.pull-up: return false
    if pull-down_ and not grant.pull-down: return false
    if open-drain_ and not grant.open-drain: return false
    return true

  on-closed -> none:
    backend := backend_
    backend_ = null
    if backend:
      // The current grant's release state, else the last one that allowed
      // the pin.
      grant := provider_.current-grant_ identity num
      release := grant ? grant.release : release_
      provider_.release-pin_ num this backend release

class SandboxGpioProvider extends ServiceProvider implements ServiceHandler:
  hardware_/GpioHardware
  policy-lookup_/Lambda?
  identities_/ContainerIdentityCache
  policies_/Map ::= {:}      // Map<string, Map<int, PinGrant>>, by image id.
  active-pins_/Map ::= {:}   // Map<int, GpioPinResource_>
  // Released pins the provider holds in their release state.
  held-pins_/Map ::= {:}     // Map<int, GpioPinBackend>

  /**
  Creates the provider.

  The $policies map image ids (strings, see `ContainerIdentity` in the
    system.containers library) to maps from pin numbers to $PinGrant
    objects or mode strings (see $PinGrant.from-mode). The $policy-lookup
    is called with the image id (a string) of a caller without an entry in
    $policies and returns such a map or null. The $identity-lookup maps a
    group id to the identity of its container (default: the system
    process); tests give their own.
  */
  constructor
      --hardware/GpioHardware=(PhysicalGpioHardware)
      --policies/Map?=null
      --policy-lookup/Lambda?=null
      --identity-lookup/Lambda?=null:
    hardware_ = hardware
    policy-lookup_ = policy-lookup
    identities_ = ContainerIdentityCache --lookup=identity-lookup
    super "system/sandbox-gpio" --major=0 --minor=1
    if policies:
      policies.do: | id grants |
        policies_[check-id_ id] = normalize-grants_ grants
    provides SandboxGpioService.SELECTOR --handler=this

  accepts-untrusted-clients -> bool:
    return true

  /**
  Sets or replaces the pin grants (`Map<int, PinGrant or mode string>`) of
    the image with the given $id. Pins of that image that the new grants
    don't allow (as they are configured) are closed.
  */
  set-policy id/string grants/Map -> none:
    policies_[check-id_ id] = normalize-grants_ grants
    revoke_ id

  /** Removes the grants of the image with the given $id and closes its pins. */
  clear-policy id/string -> none:
    policies_.remove (check-id_ id)
    revoke_ id

  /** The image id, in its canonical form; throws INVALID_ARGUMENT for anything else. */
  static check-id_ id -> string:
    if id is not string: throw "INVALID_ARGUMENT"
    parsed := null
    catch: parsed = uuid.Uuid.parse id
    if not parsed: throw "INVALID_ARGUMENT"
    return parsed.stringify

  static normalize-grants_ grants -> Map:
    if grants is not Map: throw "INVALID_ARGUMENT"
    result := {:}
    (grants as Map).do: | pin entry |
      if pin is not int: throw "INVALID_ARGUMENT"
      if entry is PinGrant: result[pin] = entry
      else if entry is string: result[pin] = PinGrant.from-mode entry
      else: throw "INVALID_ARGUMENT"
    return result

  revoke_ id/string -> none:
    active-pins_.values.do: | res/GpioPinResource_ |
      if res.identity.stringify == id and not (res.allowed-by (current-grant_ res.identity res.num)):
        res.close

  /** The current grant of $identity for $pin, or null. */
  current-grant_ identity/ContainerIdentity pin/int -> PinGrant?:
    id := identity.stringify
    grants/Map? := policies_.get id
    if not grants and policy-lookup_:
      looked := policy-lookup_.call id
      if looked is Map: grants = normalize-grants_ looked
    if not grants: return null
    return grants.get pin

  grant-for_ identity/ContainerIdentity pin/int -> PinGrant:
    grant := current-grant_ identity pin
    if not grant: throw "PERMISSION_DENIED"
    return grant

  release-pin_ num/int res/GpioPinResource_ backend/GpioPinBackend release/string -> none:
    if (active-pins_.get num) == res:
      active-pins_.remove num
    if release != "floating":
      exception := catch:
        backend.configure
            --input=(release == "pull-down" or release == "pull-up")
            --output=(release == "low" or release == "high")
            --pull-up=(release == "pull-up")
            --pull-down=(release == "pull-down")
            --open-drain=false
            --value=(release == "high" ? 1 : 0)
      if not exception:
        held-pins_[num] = backend
        return
    // Closing a physical pin disables it, without pulls (high impedance).
    catch: backend.close

  pin-resource_ client/int handle/any -> GpioPinResource_:
    if handle is not int: throw "WRONG_OBJECT_TYPE"
    res := null
    // A closed (for example revoked) pin is no longer registered.
    catch: res = resource client (handle as int)
    if res == null: throw "ALREADY_CLOSED"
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
      identity := identities_.get gid
      grant := grant-for_ identity (num as int)
      grant.check
          --input=in-b
          --output=out-b
          --pull-up=pu-b
          --pull-down=pd-b
          --open-drain=od-b
      if active-pins_.contains num: throw "ALREADY_IN_USE"
      held := held-pins_.get num
      if held:
        held-pins_.remove num
        catch: held.close
      backend := hardware_.open-pin (num as int)
          --input=in-b
          --output=out-b
          --pull-up=pu-b
          --pull-down=pd-b
          --open-drain=od-b
          --value=val
      res/GpioPinResource_? := null
      try:
        res = GpioPinResource_ this client (num as int) identity backend
            --input=in-b
            --output=out-b
            --pull-up=pu-b
            --pull-down=pd-b
            --open-drain=od-b
            --release=grant.release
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
