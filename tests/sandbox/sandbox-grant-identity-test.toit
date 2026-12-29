// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

/**
The grants of the GPIO, I2C and network providers (services/sandbox_gpio,
  services/sandbox_i2c, services/sandbox_network) name images, not group
  ids.

A group id (the `--gid` the providers learn from the VM) is a counter of the
  current boot in load order. The providers' configurations mapped group
  ids to grants, so a pin, a bus address or a network policy meant for the
  relay application went to whichever container was loaded at that place
  after the next install, removal or reboot. Besides:
  - GPIO pull-up, pull-down and open drain were not checked against the
    grant;
  - revoking a grant left the pins and devices that were open in use;
  - a client could open any number of I2C devices.

Calls the providers' handlers directly, with identities of the test (the
  system process gives them in production, see
  sandbox-storage-identity-test.toit).
*/

import expect show *
import system.containers show ContainerIdentity
import system.api.sandbox-gpio show SandboxGpioService
import system.api.sandbox-i2c show SandboxI2cService
import system.api.sandbox-network show network-policy-list
import uuid
import ...services.sandbox_gpio.gpio_service show SandboxGpioProvider MockGpioHardware PinGrant
import ...services.sandbox_i2c.i2c_service show SandboxI2cProvider MockI2cHardware MAX-DEVICES-PER-CONTAINER
import ...services.sandbox_network.core show SandboxNetworkCore

identity name/string -> ContainerIdentity:
  return ContainerIdentity
      --id=(uuid.Uuid.uuid5 "sandbox-grant-identity-test" name)
      --stamp=(ByteArray 16)

id-of name/string -> string:
  return (identity name).stringify

// Group id 3 runs the relay application in one boot and the hostile one in
// the next; group id 4 runs the relay application in the next boot.
BOOT-1 ::= {3: identity "relay"}
BOOT-2 ::= {3: identity "hostile", 4: identity "relay"}

main:
  test-gpio-by-image
  test-gpio-configuration
  test-gpio-revocation
  test-i2c-by-image
  test-i2c-bounds-and-revocation
  test-network-by-image
  print "sandbox-grant-identity-test OK"

gpio-open provider/SandboxGpioProvider gid/int pin/int -> any
    --input/bool=false --output/bool=false --pull-up/bool=false --pull-down/bool=false
    --open-drain/bool=false --value/int?=null:
  return provider.handle SandboxGpioService.OPEN-INDEX
      [pin, input, output, pull-up, pull-down, open-drain, value]
      --gid=gid
      --client=gid

test-gpio-by-image:
  // A configuration with group ids is refused.
  expect-throw "INVALID_ARGUMENT":
    SandboxGpioProvider --hardware=MockGpioHardware --policies={3: {5: "rw"}}
  [BOOT-1, BOOT-2].do: | boot/Map |
    hardware := MockGpioHardware
    provider := SandboxGpioProvider
        --hardware=hardware
        --policies={id-of "relay": {5: "rw"}}
        --identity-lookup=(:: | gid | boot.get gid)
    boot.do: | gid/int who/ContainerIdentity |
      if who == (identity "relay"):
        handle := gpio-open provider gid 5 --output --value=1
        expect (hardware.is-open 5)
        (provider.resource gid handle).close
      else:
        expect-throw "PERMISSION_DENIED": gpio-open provider gid 5 --output --value=1
    // A group id without a running container gets nothing.
    expect-throw "PERMISSION_DENIED": gpio-open provider 77 5 --output

test-gpio-configuration:
  hardware := MockGpioHardware
  provider := SandboxGpioProvider
      --hardware=hardware
      --policies={
        id-of "relay": {
          4: "r",
          5: "r,pull-up",
          6: "rw,open-drain,pull",
        },
      }
      --identity-lookup=(:: | gid | BOOT-1.get gid)
  // Pulls and open drain need their own permission, at open ...
  expect-throw "PERMISSION_DENIED": gpio-open provider 3 4 --input --pull-up
  expect-throw "PERMISSION_DENIED": gpio-open provider 3 4 --input --pull-down
  expect-throw "PERMISSION_DENIED": gpio-open provider 3 5 --input --pull-down
  expect-throw "PERMISSION_DENIED": gpio-open provider 3 4 --output --open-drain
  expect-not (hardware.is-open 4)
  h4 := gpio-open provider 3 4 --input
  h5 := gpio-open provider 3 5 --input --pull-up
  h6 := gpio-open provider 3 6 --output --open-drain --pull-up --value=1
  // ... and at configure.
  configure := : | handle input output pull-up pull-down open-drain |
    provider.handle SandboxGpioService.CONFIGURE-INDEX
        [handle, input, output, pull-up, pull-down, open-drain, null]
        --gid=3
        --client=3
  expect-throw "PERMISSION_DENIED": configure.call h4 true false true false false
  expect-throw "PERMISSION_DENIED": configure.call h4 true false false false true
  expect-throw "PERMISSION_DENIED": configure.call h4 false true false false false
  expect-throw "PERMISSION_DENIED": configure.call h5 true false false true false
  configure.call h5 true false true false false
  configure.call h6 true true false true true
  expect-throw "INVALID_ARGUMENT": PinGrant.from-mode "rw,everything"
  [h4, h5, h6].do: (provider.resource 3 it).close

test-gpio-revocation:
  hardware := MockGpioHardware
  provider := SandboxGpioProvider
      --hardware=hardware
      --policies={id-of "relay": {5: "rw", 6: "rw"}}
      --identity-lookup=(:: | gid | BOOT-1.get gid)
  h5 := gpio-open provider 3 5 --output --value=1
  h6 := gpio-open provider 3 6 --output --value=1
  // Narrowing the grant closes the pin it no longer allows (closing a
  // physical pin disables it: high impedance, no pulls).
  provider.set-policy (id-of "relay") {6: "w"}
  expect-not (hardware.is-open 5)
  expect (hardware.is-open 6)
  expect-throw "ALREADY_CLOSED":
    provider.handle SandboxGpioService.SET-INDEX [h5, 0] --gid=3 --client=3
  provider.handle SandboxGpioService.SET-INDEX [h6, 0] --gid=3 --client=3
  // Clearing it closes the rest.
  provider.clear-policy (id-of "relay")
  expect-not (hardware.is-open 6)
  expect-throw "PERMISSION_DENIED": gpio-open provider 3 6 --output
  // A pin of a policy lookup that changes is closed at its next use.
  lookup-grants := {6: "rw"}
  provider = SandboxGpioProvider
      --hardware=hardware
      --policy-lookup=(:: | id | id == (id-of "relay") ? lookup-grants : null)
      --identity-lookup=(:: | gid | BOOT-1.get gid)
  h6 = gpio-open provider 3 6 --output --value=1
  lookup-grants = {:}
  expect-throw "PERMISSION_DENIED":
    provider.handle SandboxGpioService.SET-INDEX [h6, 1] --gid=3 --client=3
  expect-not (hardware.is-open 6)

i2c-open provider/SandboxI2cProvider gid/int bus/int address/int -> any:
  return provider.handle SandboxI2cService.OPEN-INDEX [bus, address] --gid=gid --client=gid

test-i2c-by-image:
  expect-throw "INVALID_ARGUMENT":
    SandboxI2cProvider --hardware=MockI2cHardware --policies={3: {0: [0x76]}}
  [BOOT-1, BOOT-2].do: | boot/Map |
    provider := SandboxI2cProvider
        --hardware=MockI2cHardware
        --policies={id-of "relay": {0: [0x76]}}
        --identity-lookup=(:: | gid | boot.get gid)
    boot.do: | gid/int who/ContainerIdentity |
      if who == (identity "relay"):
        (provider.resource gid (i2c-open provider gid 0 0x76)).close
      else:
        expect-throw "PERMISSION_DENIED": i2c-open provider gid 0 0x76

test-i2c-bounds-and-revocation:
  hardware := MockI2cHardware
  provider := SandboxI2cProvider
      --hardware=hardware
      --policies={id-of "relay": {0: [0x76, 0x44]}}
      --identity-lookup=(:: | gid | BOOT-1.get gid)
  handles := List MAX-DEVICES-PER-CONTAINER: i2c-open provider 3 0 0x76
  expect-throw "QUOTA_EXCEEDED": i2c-open provider 3 0 0x44
  expect-equals MAX-DEVICES-PER-CONTAINER hardware.open-count
  (provider.resource 3 handles[0]).close
  handles[0] = i2c-open provider 3 0 0x44
  // Revoking 0x76 closes the devices at that address, not the other one.
  provider.set-policy (id-of "relay") {0: [0x44]}
  expect-equals 1 hardware.open-count
  expect-throw "ALREADY_CLOSED":
    provider.handle SandboxI2cService.READ-INDEX [handles[1], 1] --gid=3 --client=3
  provider.handle SandboxI2cService.READ-INDEX [handles[0], 1] --gid=3 --client=3
  provider.clear-policy (id-of "relay")
  expect-equals 0 hardware.open-count

test-network-by-image:
  expect-throw "INVALID_ARGUMENT":
    SandboxNetworkCore --policy=null --policies={3: network-policy-list "all"}
  [BOOT-1, BOOT-2].do: | boot/Map |
    core := SandboxNetworkCore
        --policy=null
        --policies={id-of "relay": network-policy-list ["relay.example.test:443"]}
        --identity-lookup=(:: | gid | boot.get gid)
        --free-memory=(:: 1024 * 1024)
    boot.do: | gid/int who/ContainerIdentity |
      if who == (identity "relay"):
        expect ((core.grant gid).allows "relay.example.test" 443 --path="/")
      else:
        expect-throw "NETWORK_DENIED": core.grant gid
    expect-throw "NETWORK_DENIED": core.grant 77
