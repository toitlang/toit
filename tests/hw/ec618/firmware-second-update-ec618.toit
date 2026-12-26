// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

/**
Tests that a second firmware update replaces one that was already committed.

Writes the running firmware to the inactive slot, twice, without a reset in
  between. Then starts a third update and abandons it after the first half.
  The program ends with a reset. The device must come back with the same
  slot and without a trial: the boot log must not contain "trial boot".

The running firmware must be validated.
*/

import ec618
import ec618.slot
import system.firmware

main:
  if firmware.is-validation-pending: throw "validate the firmware first"
  print "firmware-second-update: running from slot $(%c slot.active)"

  firmware.map: | mapping/firmware.FirmwareMapping |
    2.repeat: | i/int |
      writer := firmware.FirmwareWriter 0 mapping.size
      try:
        writer.copy mapping: null
        writer.commit
      finally:
        writer.close
      print "firmware-second-update: committed update $(i + 1)"

    writer := firmware.FirmwareWriter 0 mapping.size
    try:
      half := mapping[.. round-down (mapping.size / 2) 4096]
      writer.copy half: null
    finally:
      writer.close
    print "firmware-second-update: abandoned update 3"

  print "firmware-second-update: PASS if the device boots slot $(%c slot.active) without a trial"
  ec618.reset
