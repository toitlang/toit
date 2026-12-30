// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

/**
Tests secure connections, with and without a stored key.

Run `ble8-secure-board1.toit` on board1, first.
Once that one is running, run `ble8-secure-board2.toit` on board2.
*/

import ble show *
import expect show *

import .ble-util
import .test

TEST-SERVICE ::= BleUuid "0b0d6ff3-6f0e-4a0c-9d5e-6f3d0f7a5f10"
ENCRYPTED-CHARACTERISTIC ::= BleUuid "0b0d6ff4-6f0e-4a0c-9d5e-6f3d0f7a5f10"
DONE-CHARACTERISTIC ::= BleUuid "0b0d6ff5-6f0e-4a0c-9d5e-6f3d0f7a5f10"

ITERATIONS ::= 4

main-peripheral:
  run-test: test-peripheral

test-peripheral:
  adapter := Adapter
  peripheral := adapter.peripheral --bonding
  service := peripheral.add-service TEST-SERVICE
  service.add-characteristic ENCRYPTED-CHARACTERISTIC
      --properties=CHARACTERISTIC-PROPERTY-READ
      --permissions=CHARACTERISTIC-PERMISSION-READ-ENCRYPTED
      --value=#[42]
  done := service.add-write-only-characteristic DONE-CHARACTERISTIC --requires-response
  peripheral.deploy
  peripheral.start-advertise
      --connection-mode=BLE-CONNECT-MODE-UNDIRECTIONAL
      Advertisement --name="Test" --services=[TEST-SERVICE]

  ITERATIONS.repeat: expect-equals #[it] done.read

  // Give the central time to get the response of the last write.
  sleep --ms=1000
  adapter.close

main-central:
  run-test: test-central

test-central:
  2.repeat: | round/int |
    adapter := Adapter
    // The keys are only stored if a peripheral with bonding exists.
    if round == 1: adapter.peripheral --bonding
    central := adapter.central
    (ITERATIONS / 2).repeat: | index/int |
      identifier := find-device-with-service central TEST-SERVICE
      device := central.connect identifier --secure
      characteristics := device.discover-services.map: it.discover-characteristics
      encrypted/RemoteCharacteristic? := null
      done/RemoteCharacteristic? := null
      characteristics.do: | list/List |
        list.do: | characteristic/RemoteCharacteristic |
          if characteristic.uuid == ENCRYPTED-CHARACTERISTIC: encrypted = characteristic
          if characteristic.uuid == DONE-CHARACTERISTIC: done = characteristic
      // The connection must already be encrypted.
      expect-equals #[42] encrypted.read
      done.write #[round * ITERATIONS / 2 + index]
      device.close
    adapter.close
