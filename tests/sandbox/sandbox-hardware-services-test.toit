// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by an MIT-style license that can be
// found in the tests/LICENSE file.

/**
End-to-end tests for capability-scoped sandbox_gpio and sandbox_i2c services
  (T3.2) running real untrusted containers:
  1. GPIO pin allowlists, read-only vs output-only vs read-write grants,
     `gpio.Pin` interface conformance, exclusive ownership, and automatic pin
     release when an untrusted container exits without calling `close`.
  2. I2C `(bus, address)` allowlists across two untrusted containers,
     `serial.Device` & `serial.Registers` conformance, reserved-address and
     transfer-size rejection, and automatic cleanup on container exit.
  3. Malformed RPC argument rejection on both services.
*/

import expect show *
import gpio
import gpio.sandbox as gpio-sandbox
import i2c.sandbox as i2c-sandbox
import serial
import system.api.sandbox-gpio show SandboxGpioService SandboxGpioClient
import system.api.sandbox-i2c show SandboxI2cService SandboxI2cClient MAX-I2C-TRANSFER-BYTES
import system.containers
import ...services.sandbox_gpio.gpio_service show SandboxGpioProvider MockGpioHardware PinGrant
import ...services.sandbox_i2c.i2c_service show SandboxI2cProvider MockI2cHardware

ROLE-KEY ::= "role"

main arguments:
  if arguments is Map and arguments.contains ROLE-KEY:
    role := arguments[ROLE-KEY]
    if role == "gpio-a": run-gpio-a
    else if role == "gpio-leak": run-gpio-leak
    else if role == "gpio-reclaim": run-gpio-reclaim
    else if role == "i2c-a": run-i2c-a
    else if role == "i2c-b": run-i2c-b
    else if role == "malformed": run-malformed
    else: throw "unknown role: $role"
    return

  run-driver

run-driver -> none:
  gpio-hw := MockGpioHardware
  gpio-hw.set-external-level 4 1
  active-gpio-policy := {:}
  gpio-provider := SandboxGpioProvider
      --hardware=gpio-hw
      --policy-lookup=(:: | gid | active-gpio-policy)
  gpio-provider.install

  i2c-hw := MockI2cHardware
  // Simulate BME280 chip-id register 0xD0 = 0x60 at bus 0, address 0x76.
  i2c-hw.set-register 0 0x76 0xD0 0x60
  // Simulate a separate sensor at bus 0, address 0x44, reg 0x01 = 0xAB.
  i2c-hw.set-register 0 0x44 0x01 0xAB
  active-i2c-policy := {:}
  i2c-provider := SandboxI2cProvider
      --hardware=i2c-hw
      --policy-lookup=(:: | gid | active-i2c-policy)
  i2c-provider.install

  try:
    image := containers.current
    services := [SandboxGpioService.SELECTOR.uuid, SandboxI2cService.SELECTOR.uuid]

    // 1. GPIO grants: pin 2 output-only, pin 4 input-only, pin 5 rw; pin 9 denied.
    active-gpio-policy = {
      2: PinGrant.output,
      4: PinGrant.input,
      5: PinGrant.from-mode "rw,open-drain",
    }
    c1 := containers.start image {ROLE-KEY: "gpio-a"} --untrusted --services=services
    expect-equals 0 c1.wait
    expect-equals 1 (gpio-hw.level-of 2)
    expect-not (gpio-hw.is-open 2)
    expect-not (gpio-hw.is-open 4)
    expect-not (gpio-hw.is-open 5)

    // 2. Exclusive pin ownership + automatic release when untrusted container exits without closing.
    active-gpio-policy = {7: PinGrant.output}
    c2 := containers.start image {ROLE-KEY: "gpio-leak"} --untrusted --services=services
    expect-equals 0 c2.wait
    // Wait briefly for service framework death notification to release pin 7.
    for i := 0; i < 40 and (gpio-hw.is-open 7); i++: sleep --ms=10
    expect-not (gpio-hw.is-open 7)

    // Next container must be able to open pin 7 immediately after release!
    c3 := containers.start image {ROLE-KEY: "gpio-reclaim"} --untrusted --services=services
    expect-equals 0 c3.wait
    expect-equals 1 (gpio-hw.level-of 7)

    // 3. I2C isolation: container A allowed only (0, 0x76); container B allowed only (0, 0x44).
    active-i2c-policy = {0: [0x76]}
    c4 := containers.start image {ROLE-KEY: "i2c-a"} --untrusted --services=services
    expect-equals 0 c4.wait
    expect-equals 0x33 (i2c-hw.get-register 0 0x76 0xF4)

    active-i2c-policy = {0: [0x44]}
    c5 := containers.start image {ROLE-KEY: "i2c-b"} --untrusted --services=services
    expect-equals 0 c5.wait
    expect-equals 0 i2c-hw.open-count

    // 4. Malformed RPC arguments on both providers.
    active-gpio-policy = {2: PinGrant.output}
    active-i2c-policy = {0: [0x76]}
    c6 := containers.start image {ROLE-KEY: "malformed"} --untrusted --services=services
    expect-equals 0 c6.wait

    print "sandbox hardware services ok"
  finally:
    gpio-provider.uninstall
    i2c-provider.uninstall

run-gpio-a -> none:
  session := gpio-sandbox.open --timeout=(Duration --s=2)
  try:
    // Unpermitted pin denied.
    expect-throw "PERMISSION_DENIED": session.open-pin 9 --output
    // Mode mismatch denied: pin 4 is input-only, pin 2 is output-only.
    expect-throw "PERMISSION_DENIED": session.open-pin 4 --output
    expect-throw "PERMISSION_DENIED": session.open-pin 2 --input

    // Output pin works and conforms to gpio.Pin.
    led := session.open-pin 2 --output --value=0
    expect (led is gpio.Pin)
    pin-iface/gpio.Pin := led
    expect-equals 2 pin-iface.num
    pin-iface.set 1
    // Output-only pin cannot be read.
    expect-throw "PERMISSION_DENIED": pin-iface.get
    // Exclusive ownership: opening pin 2 again fails with ALREADY_IN_USE.
    expect-throw "ALREADY_IN_USE": session.open-pin 2 --output
    // Invalid level rejected.
    expect-throw "INVALID_ARGUMENT": pin-iface.set 2
    // Unsupported blocking edge API throws UNSUPPORTED.
    expect-throw "UNSUPPORTED": pin-iface.wait-for 1
    pin-iface.close

    // Input pin reads external level 1 and refuses set.
    btn := session.open-pin 4 --input
    expect-equals 1 btn.get
    expect-throw "PERMISSION_DENIED": btn.set 0
    btn.close

    // Read-write pin supports configure & pull settings.
    rw := session.open-pin 5 --output --value=0
    rw.set-open-drain true
    rw.configure --input --output --open-drain --value=1
    expect-equals 1 rw.get
    rw.close
  finally:
    session.close

run-gpio-leak -> none:
  // Intentionally do not close the pin before container exits!
  pin := gpio-sandbox.open-pin 7 --output --value=0 --timeout=(Duration --s=2)
  pin.set 0

run-gpio-reclaim -> none:
  pin := gpio-sandbox.open-pin 7 --output --value=1 --timeout=(Duration --s=2)
  try:
    expect-equals 7 pin.num
  finally:
    pin.close

run-i2c-a -> none:
  session := i2c-sandbox.open --timeout=(Duration --s=2)
  try:
    // Unpermitted device & unpermitted bus & reserved address rejected.
    expect-throw "PERMISSION_DENIED": session.device 0x44 --bus=0
    expect-throw "PERMISSION_DENIED": session.device 0x76 --bus=1
    expect-throw "INVALID_ARGUMENT": session.device 0x00 --bus=0
    expect-throw "INVALID_ARGUMENT": session.device 0x78 --bus=0

    dev := session.device 0x76 --bus=0
    try:
      expect (dev is serial.Device)
      iface/serial.Device := dev
      regs := iface.registers
      expect-equals 0x60 (regs.read-u8 0xD0)
      regs.write-u8 0xF4 0x33
      expect-equals 0x33 (regs.read-u8 0xF4)

      // Oversized transfer rejected.
      expect-throw "INVALID_ARGUMENT": dev.read (MAX-I2C-TRANSFER-BYTES + 1)
      expect-throw "INVALID_ARGUMENT": dev.write (ByteArray (MAX-I2C-TRANSFER-BYTES + 1))
      expect-throw "INVALID_ARGUMENT": dev.write #[]
    finally:
      dev.close
  finally:
    session.close

run-i2c-b -> none:
  dev := i2c-sandbox.open-device 0x44 --bus=0 --timeout=(Duration --s=2)
  try:
    expect-equals 0xAB (dev.registers.read-u8 0x01)
    // Cannot open container A's device.
    expect-throw "PERMISSION_DENIED":
      i2c-sandbox.open-device 0x76 --bus=0 --timeout=(Duration --s=2)
  finally:
    dev.close

class RawGpioClient_ extends SandboxGpioClient:
  raw index/int args/any -> any:
    return invoke_ index args

class RawI2cClient_ extends SandboxI2cClient:
  raw index/int args/any -> any:
    return invoke_ index args

run-malformed -> none:
  gc := RawGpioClient_
  gc.open --timeout=(Duration --s=2)
  try:
    expect-throw "WRONG_OBJECT_TYPE": gc.raw SandboxGpioService.OPEN-INDEX "bad"
    expect-throw "WRONG_OBJECT_TYPE": gc.raw SandboxGpioService.OPEN-INDEX ["x", false, true, false, false, false, 0]
    expect-throw "WRONG_OBJECT_TYPE": gc.raw SandboxGpioService.GET-INDEX "not-handle"
    expect-throw "WRONG_OBJECT_TYPE": gc.raw SandboxGpioService.SET-INDEX [1, "bad"]
    expect-throw "INVALID_ARGUMENT": gc.raw 99 null
  finally:
    gc.close

  ic := RawI2cClient_
  ic.open --timeout=(Duration --s=2)
  try:
    expect-throw "WRONG_OBJECT_TYPE": ic.raw SandboxI2cService.OPEN-INDEX "bad"
    expect-throw "WRONG_OBJECT_TYPE": ic.raw SandboxI2cService.READ-INDEX [1, "bad"]
    expect-throw "WRONG_OBJECT_TYPE": ic.raw SandboxI2cService.WRITE-INDEX [1, "not-bytes"]
    expect-throw "WRONG_OBJECT_TYPE": ic.raw SandboxI2cService.READ-ADDRESS-INDEX [1, "bad", 1]
    expect-throw "WRONG_OBJECT_TYPE": ic.raw SandboxI2cService.WRITE-ADDRESS-INDEX [1, #[0], "bad"]
    expect-throw "INVALID_ARGUMENT": ic.raw 99 null
  finally:
    ic.close
