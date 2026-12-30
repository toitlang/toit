// Copyright (C) 2024 Toitware ApS.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

/**
Tests the BLE functionality.

Run `ble1-board1.toit` on board1, first.
Once that one is running, run `ble1-board2.toit` on board2.
*/

import ble show *
import expect show *
import monitor

import .ble-util
import .test
import .variants

SERVICE-TEST ::= BleUuid Variant.CURRENT.ble1-service
SERVICE-TEST2 ::= BleUuid Variant.CURRENT.ble1-service2

CHARACTERISTIC-READ-ONLY ::= BleUuid "77d0b04e-bf49-4048-a4cd-fb46be32ebd0"
CHARACTERISTIC-READ-ONLY-CALLBACK ::= BleUuid "9e9f578c-745b-41ec-b0f6-7773157bb5a9"
CHARACTERISTIC-READ-ONLY-LATE ::= BleUuid "4b0c5a2e-6d0b-4f0e-9a37-0f6f5f3c8d11"
CHARACTERISTIC-READ-ONLY-SLOW ::= BleUuid "0c1d5a53-2f0a-4c3e-8a56-5f8d2c1b7e90"
CHARACTERISTIC-NOTIFY ::= BleUuid "f9f9815f-62a5-49d5-8361-c4c309cee612"
CHARACTERISTIC-NOTIFY2 ::= BleUuid "a2aef737-c09f-4f8f-bd6c-f80b993300ef"
CHARACTERISTIC-INDICATE ::= BleUuid "01dc8c2f-038d-4f75-b836-b6c4245b23ad"
CHARACTERISTIC-INDICATE2 ::= BleUuid "75ecbe49-5454-48b7-975e-21c1a07bcca9"
CHARACTERISTIC-WRITE-ONLY ::= BleUuid "1a1bb179-c006-4217-a57b-342e24eca694"
CHARACTERISTIC-WRITE-ONLY-WITH-RESPONSE ::= BleUuid "8e00e1c7-1b90-4f23-8dc9-384134606fc2"
CHARACTERISTIC-WRITE-ONLY-SLOW-HANDLER ::= BleUuid "3a6f1d0e-52c7-4a19-9f0b-6f1c0d8a7e25"

STORED-VALUE-COUNT ::= 16
STORED-VALUE-UPDATE-COUNT ::= 16

VALUE-BYTES ::= #[0x70, 0x17]
VALUE-STRING ::= "7017"

stored-value-uuid index/int -> BleUuid:
  return BleUuid "d973$(%04x (0xb00 + index))-1b2c-4f8a-8c7d-9a1b2c3d4e5f"

callback-value iteration/int counter/int -> ByteArray:
  return iteration == 0
      ? #[counter]
      : ByteArray 512 --initial=counter

main-peripheral:
  run-test:
    // Run twice to make sure the `close` works correctly.
    2.repeat:
      run-peripheral-test --iteration=it

run-peripheral-test --iteration/int:
  print "Iteration $iteration"
  adapter := Adapter
  adapter.set-preferred-mtu 527  // Maximum value.
  peripheral := adapter.peripheral

  service1 := peripheral.add-service SERVICE-TEST
  service2 := peripheral.add-service SERVICE-TEST2

  value := iteration == 0 ? VALUE-BYTES : VALUE-STRING
  read-only := service1.add-read-only-characteristic CHARACTERISTIC-READ-ONLY --value=value
  read-only-callback := service1.add-read-only-characteristic CHARACTERISTIC-READ-ONLY-CALLBACK --value=null

  callback-task-done := monitor.Latch
  // We don't shut down correctly the second time, but we don't want the task
  // stop the program from terminating.
  is-background := (iteration == 1)
  task --background=is-background::
    counter := 0
    read-only-callback.handle-read-request:
      callback-value iteration counter++
    callback-task-done.set null

  read-only-late := service1.add-read-only-characteristic CHARACTERISTIC-READ-ONLY-LATE --value=null
  task --background=is-background::
    is-first := true
    // The late reply might end the first handler.
    2.repeat:
      catch: read-only-late.handle-read-request --timeout-ms=200:
        if is-first:
          is-first = false
          sleep --ms=500
        #[42]

  read-only-slow := service1.add-read-only-characteristic CHARACTERISTIC-READ-ONLY-SLOW --value=null
  task --background=is-background::
    count := 0
    catch: read-only-slow.handle-read-request:
      index := count++
      if index % 2 == 0: sleep --ms=300
      #[index]

  stored-values := List STORED-VALUE-COUNT:
    service1.add-read-only-characteristic (stored-value-uuid it) --value=#[it]
  STORED-VALUE-COUNT.repeat:
    stored-values[it].set-value #[it + 1]
  STORED-VALUE-UPDATE-COUNT.repeat:
    stored-values[0].set-value (ByteArray 512 --initial=it)

  notify := service1.add-notification-characteristic CHARACTERISTIC-NOTIFY
  notify2 := service1.add-characteristic CHARACTERISTIC-NOTIFY2
      --properties=CHARACTERISTIC-PROPERTY-NOTIFY | CHARACTERISTIC-PROPERTY-READ | CHARACTERISTIC-PROPERTY-WRITE
      --permissions=CHARACTERISTIC-PERMISSION-READ | CHARACTERISTIC-PERMISSION-WRITE
  indicate := service2.add-indication-characteristic CHARACTERISTIC-INDICATE
  indicate2 := service2.add-characteristic CHARACTERISTIC-INDICATE2
      --properties=CHARACTERISTIC-PROPERTY-INDICATE | CHARACTERISTIC-PROPERTY-READ | CHARACTERISTIC-PROPERTY-WRITE
      --permissions=CHARACTERISTIC-PERMISSION-READ | CHARACTERISTIC-PERMISSION-WRITE
  write-only := service2.add-write-only-characteristic CHARACTERISTIC-WRITE-ONLY
  write-only-with-response := service2.add-write-only-characteristic
      --requires-response
      CHARACTERISTIC-WRITE-ONLY-WITH-RESPONSE
  write-only-slow-handler := service2.add-write-only-characteristic
      --requires-response
      CHARACTERISTIC-WRITE-ONLY-SLOW-HANDLER

  // The handler is too late for the first write. When it is done, the next write is already
  // waiting. It must be handled as well, before the client gets an answer.
  slow-handler-done := monitor.Latch
  task --background=is-background::
    received := []
    write-only-slow-handler.handle-write-request --timeout-ms=200: | data/ByteArray |
      received.add data
      if received.size == 1: sleep --ms=300
      if received.size == 3: slow-handler-done.set received

  peripheral.deploy

  // Read the handles and make sure they are all different.
  seen-handles := {}
  seen-handles.add-all [read-only.handle, read-only-callback.handle, notify.handle, indicate.handle, write-only.handle, write-only-with-response.handle]
  expect-equals 6 seen-handles.size

  advertisement := Advertisement
      --name="Test"
      --services=[SERVICE-TEST]
  peripheral.start-advertise --connection-mode=BLE-CONNECT-MODE-UNDIRECTIONAL advertisement

  data := #[]
  while data.size < 5:
    data += write-only.read
  expect-equals #[0, 1, 2, 3, 4] data

  data = #[]
  while data.size < 5:
    data += write-only-with-response.read
  expect-equals #[0, 1, 2, 3, 4] data

  expect-equals [#[0], #[1], #[2]] slow-handler-done.get

  // Notifications and indications use different mechanisms for read-requests and subscriptions.
  // The 'write' is sent to all subscribers.
  // The 'handle-read-request' is activated for each read-request.

  task --background=is-background::
    notify.handle-read-request:
      #['F', 'O', 'O']

  task --background=is-background::
    indicate.handle-read-request:
      #['B', 'A', 'R']

  notify.write value
  indicate.write value

  task --background=is-background::
    notify2.handle-write-request: | chunk/ByteArray |
      notify2.set-value chunk
  task --background=is-background::
    indicate2.handle-write-request: | chunk/ByteArray |
      notify2.set-value null  // Clear the value.
      indicate2.set-value chunk

  notify2.write #[0x01, 0x02]
  indicate2.write #[0x03, 0x04]

  data = write-only.read
  if iteration == 0:
    expect data.size < 500
  else:
    expect-equals 512 data.size

  counter := 0
  while true:  // We use a loop so we can break out of the handle function.
    write-only-with-response.handle-write-request: | chunk/ByteArray |
      expect-equals #[counter++] chunk
      if counter == 5:
        break
    unreachable

  data = write-only.read  // Wait for data from the client
  expect-equals #['n', 'o', 'w'] data

  // At this data was accumulated in the write-only-with-response characteristic.
  // The handle call should get all of the data.
  while true:  // We use a loop so we can break out of the handle function.
    write-only-with-response.handle-write-request: | chunk/ByteArray |
      expect-equals #[0, 1, 2, 3, 4] chunk
      break
    unreachable

  if iteration == 0:
    // In the first iteration close correctly down.
    // In the second one, we let the resource-group do the clean up.
    print "closing things down"
    adapter.close
    callback-task-done.get
  print "end of iteration"

main-central:
  run-test:
    // Run twice to make sure the `close` works correctly.
    2.repeat:
      run-central-test --iteration=it
      // Give the other side time to shut down.
      if it == 0: sleep --ms=500

run-central-test --iteration/int:
  print "Iteration $iteration"
  adapter := Adapter

  if iteration == 1:
    adapter.set-preferred-mtu 527  // Maximum value.

  central := adapter.central

  address := find-device-with-service central SERVICE-TEST
  remote-device := central.connect address

  if iteration == 0:
    expect remote-device.mtu < 500
  else:
    expect remote-device.mtu == 527

  expect-throw "INVALID_ARGUMENT":
    // The ESP32 does not support discovering multiple services at once.
    remote-device.discover-services [SERVICE-TEST, SERVICE-TEST2]

  if iteration == 0:
    service-list := remote-device.discover-services [SERVICE-TEST]
    expect-equals 1 service-list.size
    service-list = remote-device.discover-services [SERVICE-TEST2]
    expect-equals 1 service-list.size
  else if iteration == 1:
    all-services := remote-device.discover-services
    // The device might expose other services. Specifically, 1800 (Generic Access) and 1801 (Generic Attribute).
    expect all-services.size >= 2

  services := remote-device.discovered-services

  read-only/RemoteCharacteristic? := null
  read-only-callback/RemoteCharacteristic? := null
  read-only-late/RemoteCharacteristic? := null
  read-only-slow/RemoteCharacteristic? := null
  notify/RemoteCharacteristic? := null
  notify2/RemoteCharacteristic? := null
  indicate/RemoteCharacteristic? := null
  indicate2/RemoteCharacteristic? := null
  write-only/RemoteCharacteristic? := null
  write-only-with-response/RemoteCharacteristic? := null
  write-only-slow-handler/RemoteCharacteristic? := null
  stored-values := List STORED-VALUE-COUNT

  services.do: | service/RemoteService |
    characteristics := service.discover-characteristics
    characteristics.do: | characteristic/RemoteCharacteristic |
      if characteristic.uuid == CHARACTERISTIC-READ-ONLY: read-only = characteristic
      if characteristic.uuid == CHARACTERISTIC-READ-ONLY-CALLBACK: read-only-callback = characteristic
      if characteristic.uuid == CHARACTERISTIC-READ-ONLY-LATE: read-only-late = characteristic
      if characteristic.uuid == CHARACTERISTIC-READ-ONLY-SLOW: read-only-slow = characteristic
      if characteristic.uuid == CHARACTERISTIC-NOTIFY: notify = characteristic
      if characteristic.uuid == CHARACTERISTIC-NOTIFY2: notify2 = characteristic
      if characteristic.uuid == CHARACTERISTIC-INDICATE: indicate = characteristic
      if characteristic.uuid == CHARACTERISTIC-INDICATE2: indicate2 = characteristic
      if characteristic.uuid == CHARACTERISTIC-WRITE-ONLY: write-only = characteristic
      if characteristic.uuid == CHARACTERISTIC-WRITE-ONLY-WITH-RESPONSE: write-only-with-response = characteristic
      if characteristic.uuid == CHARACTERISTIC-WRITE-ONLY-SLOW-HANDLER: write-only-slow-handler = characteristic
      STORED-VALUE-COUNT.repeat:
        if characteristic.uuid == (stored-value-uuid it): stored-values[it] = characteristic

  // Read the handles and make sure they are all different.
  seen-handles := {}
  seen-handles.add-all [read-only.handle, read-only-callback.handle, notify.handle, indicate.handle, write-only.handle, write-only-with-response.handle]
  expect-equals 6 seen-handles.size

  notify-latch := monitor.Latch
  notify2-latch := monitor.Latch
  indicate-latch := monitor.Latch
  indicate2-latch := monitor.Latch
  notify.subscribe
  notify2.subscribe
  indicate.subscribe
  indicate2.subscribe
  task::
    notify-latch.set notify.wait-for-notification
  task::
    notify2-latch.set notify2.wait-for-notification
  task::
    indicate-latch.set indicate.wait-for-notification
  task::
    indicate2-latch.set indicate2.wait-for-notification

  value := iteration == 0 ? VALUE-BYTES : VALUE-STRING.to-byte-array

  expect-equals value read-only.read

  5.repeat:
    expect-equals (callback-value iteration it) read-only-callback.read

  // The first read fails, because the peripheral replies too late.
  // This must not affect the next read.
  expect-not-null (catch: read-only-late.read)
  sleep --ms=500
  expect-equals #[42] read-only-late.read

  // The program gives up on a read. A later read must not get the answer of the first one,
  // neither if the answer arrives during the later read, nor if it arrives before.
  [0, 500].do: | pause-ms/int |
    expect-equals DEADLINE-EXCEEDED-ERROR (catch: with-timeout --ms=100: read-only-slow.read)
    sleep --ms=pause-ms
    expect-equals #[pause-ms == 0 ? 1 : 3] read-only-slow.read

  STORED-VALUE-COUNT.repeat:
    expected := it == 0
        ? ByteArray 512 --initial=STORED-VALUE-UPDATE-COUNT - 1
        : #[it + 1]
    expect-equals expected stored-values[it].read

  // The same for a value that needs more than one packet.
  // The first answer can't arrive within a millisecond.
  5.repeat:
    expect-equals DEADLINE-EXCEEDED-ERROR (catch: with-timeout --ms=1: stored-values[0].read)
    expect-equals (ByteArray 512 --initial=STORED-VALUE-UPDATE-COUNT - 1) stored-values[0].read

  5.repeat:
    write-only.write #[it]

  5.repeat:
    write-only-with-response.write #[it]

  expect-not-null (catch: write-only-slow-handler.write #[0])
  write-only-slow-handler.write #[1]
  write-only-slow-handler.write #[2]

  expect-equals value notify-latch.get
  expect-equals value indicate-latch.get

  // We can also read from the notify/indicate characteristics.
  expect-equals #['F', 'O', 'O'] notify.read
  expect-equals #['B', 'A', 'R'] indicate.read

  // Check that the last notification/indication value is saved and can be read.
  expect-equals #[0x01, 0x02] notify2-latch.get
  expect-equals #[0x03, 0x04] indicate2-latch.get

  expect-equals #[0x01, 0x02] notify2.read
  expect-equals #[0x03, 0x04] indicate2.read

  notify2.write #[0x05, 0x06]
  expect-equals #[0x05, 0x06] notify2.read

  indicate2.write #[0x07, 0x08]
  expect-equals #[0x07, 0x08] indicate2.read
  // The notify2 value should be cleared.
  expect-equals #[] notify2.read

  expect-throw "OUT_OF_RANGE":
    // Check that the MTU is enforced.
    // Remember that the payload is the MTU minus 3.
    write-only.write (ByteArray remote-device.mtu - 2)

  max-packet-size/int := ?
  if iteration == 0:
    max-packet-size = remote-device.mtu - 3
  else:
    max-packet-size = 512
  write-only.write (ByteArray max-packet-size)

  // Give the peripheral time to set up the write-handler.
  sleep --ms=200

  5.repeat:
    write-only-with-response.write #[it]

  // Give the peripheral time to uninitialize the handler.
  sleep --ms=200

  // Write into the characteristic that doesn't have any 'read' or handler.
  5.repeat:
    write-only-with-response.write #[it]
  // Signal that the data was sent.
  write-only.write #['n', 'o', 'w']

  if iteration == 0:
    // In the first iteration close correctly down.
    // In the second one, we let the resource-group do the clean up.
    print "closing things down"
    adapter.close
  print "end of iteration"
