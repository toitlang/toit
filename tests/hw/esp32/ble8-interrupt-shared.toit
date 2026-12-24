// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

/**
Tests that BLE objects still work after operations have been interrupted by a
  timeout or by canceling the task.

Run `ble8-interrupt-board1.toit` on board1, first.
Once that one is running, run `ble8-interrupt-board2.toit` on board2.
*/

import ble show *
import expect show *
import monitor

import .ble-util
import .test
import .variants

// The test never runs together with the 'ble7' test.
TEST-SERVICE ::= BleUuid Variant.CURRENT.ble7-service
SLOW-CHARACTERISTIC ::= BleUuid "6a1c7f1e-8a0b-4b50-9c1d-2f4be2a90c11"
NOTIFY-CHARACTERISTIC ::= BleUuid "6a1c7f1e-8a0b-4b50-9c1d-2f4be2a90c12"
DONE-CHARACTERISTIC ::= BleUuid "6a1c7f1e-8a0b-4b50-9c1d-2f4be2a90c13"

HANDLER-MS ::= 300
CONNECTION-COUNT ::= 6

main-peripheral:
  run-test: test-peripheral

test-peripheral:
  adapter := Adapter
  peripheral := adapter.peripheral

  service := peripheral.add-service TEST-SERVICE
  slow := service.add-write-only-characteristic --requires-response SLOW-CHARACTERISTIC
  service.add-notification-characteristic NOTIFY-CHARACTERISTIC
  done := service.add-write-only-characteristic DONE-CHARACTERISTIC
  peripheral.deploy

  task --background::
    slow.handle-write-request --timeout-ms=2_000: sleep --ms=HANDLER-MS

  // Advertising stops when a central connects.
  task --background::
    while true:
      catch:
        peripheral.start-advertise
            --connection-mode=BLE-CONNECT-MODE-UNDIRECTIONAL
            Advertisement --name="Test" --services=[TEST-SERVICE]
      sleep --ms=200

  done.read

  peripheral.close
  adapter.close

main-central:
  run-test: test-central

test-central:
  // An interrupted start doesn't keep the adapter.
  catch: with-timeout --us=1: Adapter
  adapter := Adapter
  central := adapter.central
  identifier := find-device-with-service central TEST-SERVICE

  test-scan central
  test-close central identifier

  device := connect central identifier
  characteristics := (device.discover-services [TEST-SERVICE])[0].discover-characteristics
  find := : | uuid/BleUuid | (characteristics.filter: it.uuid == uuid)[0]
  test-write (find.call SLOW-CHARACTERISTIC)
  test-subscribe (find.call NOTIFY-CHARACTERISTIC)
  (find.call DONE-CHARACTERISTIC).write #[1]

  device.close
  adapter.close

/** A scan that is interrupted must not end the next one. */
test-scan central/Central:
  3.repeat:
    expect-throw DEADLINE-EXCEEDED-ERROR:
      with-timeout --ms=200: central.scan: null
    duration := Duration.of: central.scan --duration=(Duration --ms=500): null
    expect duration.in-ms >= 400

/** Connections that are closed in canceled tasks must not use up all connections. */
test-close central/Central identifier:
  CONNECTION-COUNT.repeat:
    is-connected := monitor.Latch
    is-closed := monitor.Latch
    connection-task := task::
      device := connect central identifier
      try:
        is-connected.set true
        sleep --ms=10_000
      finally:
        try:
          device.close
        finally:
          critical-do: is-closed.set true
    is-connected.get
    connection-task.cancel
    is-closed.get
    expect central.remotes-devices_.is-empty

/**
Connects to the peripheral.

The peripheral might not advertise yet after the last connection. Also, NimBLE refuses a
  new connection while an earlier one to the same device is still ending. This can happen
  when the earlier one was closed in a canceled task, since that doesn't wait.
*/
connect central/Central identifier -> RemoteDevice:
  4.repeat:
    catch: return central.connect identifier
    sleep --ms=300
  return central.connect identifier

/** A write must wait for its own answer, and not for the one of an earlier write. */
test-write characteristic/RemoteCharacteristic:
  3.repeat:
    expect-throw DEADLINE-EXCEEDED-ERROR:
      with-timeout --ms=100: characteristic.write #[0]
    // The peripheral still needs 200ms for the first write, and then 300ms for this one.
    duration := Duration.of: characteristic.write #[1]
    expect duration.in-ms >= HANDLER-MS + 100

/** Subscribing and unsubscribing have to wait for the answer each time. */
test-subscribe characteristic/RemoteCharacteristic:
  5.repeat:
    [
      :: characteristic.subscribe,
      :: characteristic.unsubscribe,
    ].do: | operation/Lambda |
      catch --unwind=(: it != DEADLINE-EXCEEDED-ERROR):
        with-timeout --us=100: operation.call
      // An answer takes at least one connection interval.
      duration := Duration.of: operation.call
      expect duration.in-ms >= 2
