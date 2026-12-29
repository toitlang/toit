// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

// A grant that is narrowed takes away what an open handle uses, and the
// handles a container holds are bounded.
//
// GPIO: a pin opened with a pull-up (or open drain) stayed open with it
//   after `set-policy` took the pull-up (open drain) away: the provider
//   compared only input and output, and every later read or write checked
//   only read and write.

import expect show *
import system.containers show ContainerIdentity
import system.api.sandbox-gpio show SandboxGpioService
import system.api.sandbox-i2c show SandboxI2cService
import uuid
import ...services.sandbox_gpio.gpio_service show SandboxGpioProvider MockGpioHardware PinGrant
import ...services.sandbox_i2c.i2c_service show SandboxI2cProvider MockI2cHardware MAX-DEVICES-PER-CONTAINER MAX-DEVICES

RELAY ::= ContainerIdentity
    --id=(uuid.Uuid.uuid5 "sandbox-grant-revocation-test" "relay")
    --stamp=(ByteArray 16)
RELAY-ID ::= RELAY.stringify

main:
  test-gpio-pull-revoked
  test-gpio-release-state
  test-i2c-devices-per-container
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

/**
The state a pin is left in when it is released: high impedance without
  pulls (floating) unless its grant names another ("release=low",
  "release=high", "release=pull-down", "release=pull-up"), which the
  provider then holds until the pin is opened again.
*/
test-gpio-release-state:
  hardware := MockGpioHardware
  gpio := SandboxGpioProvider
      --hardware=hardware
      --policies={RELAY-ID: {5: "w,release=low", 6: "w", 7: "r,release=pull-down"}}
      --identity-lookup=(:: | gid | gid == 3 ? RELAY : null)
  open-pin gpio 5 --output --value=1
  open-pin gpio 6 --output --value=1
  open-pin gpio 7 --input
  expect-equals 1 (hardware.level-of 5)
  gpio.clear-policy RELAY-ID
  // Pin 5 is held low, pin 6 is released (floating), pin 7 has a pull-down.
  expect (hardware.is-open 5)
  expect hardware.open-pins[5].output
  expect-equals 0 (hardware.level-of 5)
  expect-not (hardware.is-open 6)
  expect (hardware.is-open 7)
  expect hardware.open-pins[7].pull-down
  expect-not hardware.open-pins[7].output
  // Opened again: the provider's hold ends.
  gpio.set-policy RELAY-ID {5: "w"}
  h5 := open-pin gpio 5 --output --value=1
  expect-equals 1 (hardware.level-of 5)
  gpio.clear-policy RELAY-ID
  expect-not (hardware.is-open 5)
  expect-throw "INVALID_ARGUMENT": PinGrant.from-mode "w,release=sideways"

/**
I2C: the bound of open devices was per service client, and a container
  may open many clients (32 to one provider): 5 clients of one container
  held 20 devices. Now at most MAX-DEVICES-PER-CONTAINER per container
  (group id), and MAX-DEVICES for the provider.
*/
test-i2c-devices-per-container:
  others := List 8: ContainerIdentity
      --id=(uuid.Uuid.uuid5 "sandbox-grant-revocation-test" "other-$it")
      --stamp=(ByteArray 16)
  policies := {RELAY-ID: {0: [0x76]}}
  others.do: | other/ContainerIdentity | policies[other.stringify] = {0: [0x76]}
  i2c := SandboxI2cProvider
      --hardware=MockI2cHardware
      --policies=policies
      --identity-lookup=(:: | gid | gid == 3 ? RELAY : others[gid - 10])
  opened := 0
  5.repeat: | client |
    MAX-DEVICES-PER-CONTAINER.repeat:
      exception := catch:
        i2c.handle SandboxI2cService.OPEN-INDEX [0, 0x76] --gid=3 --client=100 + client
      if not exception: opened++
  print "i2c: devices one container holds through 5 clients: $opened"
  expect-equals MAX-DEVICES-PER-CONTAINER opened
  // Other containers: up to the provider's bound.
  others.size.repeat: | i |
    MAX-DEVICES-PER-CONTAINER.repeat:
      exception := catch:
        i2c.handle SandboxI2cService.OPEN-INDEX [0, 0x76] --gid=10 + i --client=200 + i
      if not exception: opened++
  expect-equals MAX-DEVICES opened
