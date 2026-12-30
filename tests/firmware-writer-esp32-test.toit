// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *

import ..system.extensions.esp32.firmware

/** The firmware service of the ESP32. Its primitives don't exist on the host. */
class TestFirmwareServiceProvider extends FirmwareServiceProvider:
  is-validation-pending/bool := true

main:
  provider := TestFirmwareServiceProvider

  // Writing a new firmware would overwrite the one the device rolls back to.
  expect-throw "FIRMWARE_NOT_VALIDATED": provider.firmware-writer-open 0 0 16

  // Once the firmware is validated, the service starts to write.
  provider.is-validation-pending = false
  expect-throw "PRIMITIVE_LOOKUP_FAILED": provider.firmware-writer-open 0 0 16
