// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by an MIT-style license that can be
// found in the lib/LICENSE file.

/**
Capability-scoped GPIO pins for sandboxed containers (experimental).

`SandboxPin` implements $gpio.Pin, so drivers taking a `gpio.Pin` work
  unmodified inside untrusted containers when granted pin access by the
  `services/sandbox_gpio/` provider.

```
import gpio.sandbox as gpio-sandbox

main:
  led := gpio-sandbox.open-pin 2 --output --value=1
  try:
    led.set 0
  finally:
    led.close
```
*/

import gpio
import system.api.sandbox-gpio show *
import system.services show ServiceResourceProxy

/**
Opens a capability-scoped GPIO session. Prefer $open-pin for single pins, or
  reuse a $SandboxGpioSession across multiple pins.
*/
open --timeout/Duration=(Duration --ms=100) -> SandboxGpioSession:
  return SandboxGpioSession.internal_ (open-sandbox-gpio --timeout=timeout)

/**
Opens pin $num through $SandboxGpioService and returns a $SandboxPin that
  owns its service session and closes it on $SandboxPin.close.
*/
open-pin num/int
    --input/bool=false
    --output/bool=false
    --pull-up/bool=false
    --pull-down/bool=false
    --open-drain/bool=false
    --value/int?=null
    --timeout/Duration=(Duration --ms=100)
    -> SandboxPin:
  client := open-sandbox-gpio --timeout=timeout
  try:
    handle := client.open-pin num input output pull-up pull-down open-drain value
    return SandboxPin.internal_ client handle num
        --input=input
        --output=output
        --pull-up=pull-up
        --pull-down=pull-down
        --open-drain=open-drain
        --owns-client=true
  finally: | is-exception _ |
    if is-exception: client.close

/** A reusable session to $SandboxGpioService for opening multiple pins. */
class SandboxGpioSession:
  client_/SandboxGpioClient

  constructor.internal_ .client_:

  open-pin num/int
      --input/bool=false
      --output/bool=false
      --pull-up/bool=false
      --pull-down/bool=false
      --open-drain/bool=false
      --value/int?=null
      -> SandboxPin:
    handle := client_.open-pin num input output pull-up pull-down open-drain value
    return SandboxPin.internal_ client_ handle num
        --input=input
        --output=output
        --pull-up=pull-up
        --pull-down=pull-down
        --open-drain=open-drain
        --owns-client=false

  close -> none:
    client_.close

/** A $gpio.Pin proxied through $SandboxGpioService. */
class SandboxPin extends ServiceResourceProxy implements gpio.Pin:
  num/int
  owns-client_/bool
  input_/bool := false
  output_/bool := false
  pull-up_/bool := false
  pull-down_/bool := false
  open-drain_/bool := false

  constructor.internal_ client/SandboxGpioClient handle/int .num
      --input/bool
      --output/bool
      --pull-up/bool
      --pull-down/bool
      --open-drain/bool
      --owns-client/bool:
    owns-client_ = owns-client
    input_ = input
    output_ = output
    pull-up_ = pull-up
    pull-down_ = pull-down
    open-drain_ = open-drain
    super client handle

  gpio-client_ -> SandboxGpioClient:
    return client_ as SandboxGpioClient

  get -> int:
    if is-closed: throw "ALREADY_CLOSED"
    return gpio-client_.get handle_

  set value/int -> none:
    if is-closed: throw "ALREADY_CLOSED"
    gpio-client_.set handle_ value

  config --input/bool=false --output/bool=false --open-drain/bool=false -> none:
    configure --input=input --output=output --pull-up=pull-up_ --pull-down=pull-down_ --open-drain=open-drain

  configure -> none
      --input/bool=false
      --output/bool=false
      --pull-up/bool=false
      --pull-down/bool=false
      --open-drain/bool=false
      --value/int?=null:
    if is-closed: throw "ALREADY_CLOSED"
    gpio-client_.configure handle_ input output pull-up pull-down open-drain value
    input_ = input
    output_ = output
    pull-up_ = pull-up
    pull-down_ = pull-down
    open-drain_ = open-drain

  set-open-drain value/bool -> none:
    configure --input=input_ --output=output_ --pull-up=pull-up_ --pull-down=pull-down_ --open-drain=value

  set-pull --up/bool=false --down/bool=false --off/bool=false -> none:
    count := (up ? 1 : 0) + (down ? 1 : 0) + (off ? 1 : 0)
    if count != 1: throw "INVALID_ARGUMENT"
    configure --input=input_ --output=output_ --pull-up=up --pull-down=down --open-drain=open-drain_

  /** Edge-triggered interrupts are not supported over RPC. */
  do [block] -> none:
    throw "UNSUPPORTED"

  /** Level waits are not supported over RPC. */
  wait-for value -> none:
    throw "UNSUPPORTED"

  close -> none:
    super
    if owns-client_: client_.close
