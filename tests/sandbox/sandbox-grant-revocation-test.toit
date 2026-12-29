// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

// A grant that is narrowed takes away what an open handle uses.
//
// GPIO: a pin opened with a pull-up (or open drain) stayed open with it
//   after `set-policy` took the pull-up (open drain) away: the provider
//   compared only input and output, and every later read or write checked
//   only read and write.

import expect show *
import system.containers show ContainerIdentity
import system.api.sandbox-gpio show SandboxGpioService
import uuid
import ...services.sandbox_gpio.gpio_service show SandboxGpioProvider MockGpioHardware

RELAY ::= ContainerIdentity
    --id=(uuid.Uuid.uuid5 "sandbox-grant-revocation-test" "relay")
    --stamp=(ByteArray 16)
RELAY-ID ::= RELAY.stringify

main:
  test-gpio-pull-revoked
  print "sandbox-grant-revocation-test OK"

open-pin gpio/SandboxGpioProvider num/int
    --input/bool=false
    --output/bool=false
    --pull-up/bool=false
    --open-drain/bool=false
    --value/int?=null -> any:
  arguments := [num, input, output, pull-up, false, open-drain, value]
  return gpio.handle SandboxGpioService.OPEN-INDEX arguments --gid=3 --client=3

test-gpio-pull-revoked:
  hardware := MockGpioHardware
  gpio := SandboxGpioProvider
      --hardware=hardware
      --policies={RELAY-ID: {5: "r,pull-up", 6: "w,open-drain", 7: "r,pull-up"}}
      --identity-lookup=(:: | gid | gid == 3 ? RELAY : null)
  h5 := open-pin gpio 5 --input --pull-up
  h6 := open-pin gpio 6 --output --open-drain --value=1
  // Pin 7 is opened without the pull-up: narrowing its grant doesn't touch it.
  h7 := open-pin gpio 7 --input
  gpio.set-policy RELAY-ID {5: "r", 6: "w", 7: "r"}
  print "pin 5 open: $(hardware.is-open 5), pin 6 open: $(hardware.is-open 6)"
  expect-not (hardware.is-open 5)
  expect-not (hardware.is-open 6)
  expect (hardware.is-open 7)
  expect-throw "ALREADY_CLOSED":
    gpio.handle SandboxGpioService.GET-INDEX h5 --gid=3 --client=3
  expect-throw "ALREADY_CLOSED":
    gpio.handle SandboxGpioService.SET-INDEX [h6, 0] --gid=3 --client=3
  expect-equals 0 (gpio.handle SandboxGpioService.GET-INDEX h7 --gid=3 --client=3)

  // A pull-up pin whose grant a policy lookup narrows: closed at its next use.
  policy/Map := {5: "r,pull-up"}
  hardware = MockGpioHardware
  gpio = SandboxGpioProvider
      --hardware=hardware
      --policy-lookup=(:: | id | id == RELAY-ID ? policy : null)
      --identity-lookup=(:: | gid | gid == 3 ? RELAY : null)
  h5 = open-pin gpio 5 --input --pull-up
  policy = {5: "r"}
  expect-throw "PERMISSION_DENIED":
    gpio.handle SandboxGpioService.GET-INDEX h5 --gid=3 --client=3
  expect-not (hardware.is-open 5)
