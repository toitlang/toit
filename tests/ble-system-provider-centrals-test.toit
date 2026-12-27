// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

// Two connections as central at once, with the policy of the provider that is
// built into the ESP32 firmware and an emulated controller.

import ble show *
import ble.v2
import expect show *
import io
import monitor
import ble.implementation_.attribute-server as attributes
import ble.transport

import ..system.extensions.esp32.ble as system-ble
import .ble-fixture as fixture
import .ble-multilink-test as links
import .ble-receive-flow-fixture as flow

main:
  with-timeout --ms=20_000:
    test-two-connections
    test-failed-second-connection
    test-connect-while-idle-controller-closes
    test-change-of-role

/** A controller with the emulated peripherals. */
class Radio extends flow.Radio:
  closing/monitor.Latch ::= monitor.Latch
  // Set to hold back the end of the transport.
  release/monitor.Latch? := null
  // The status of the next connections. Zero if they succeed.
  connection-status/int := 0
  servers_/Map ::= {:}
  handles_/Set ::= {}

  constructor: auto-disconnect = true

  receive -> ByteArray:
    try:
      return super
    finally: | is-exception _ |
      if is-exception and release:
        critical-do --no-respect-deadline:
          closing.set true
          release.get

  run -> none:
    fixture.initialize-replies this --receive-flow
    fixture.reply this #[1, 0x33, 0x0c, 7, 0, 4, 0, 6, 0, 0, 0] #[]
    fixture.reply this #[1, 0x31, 0x0c, 1, 1] #[]
    while true:
      packet := sent.take
      if packet[0] == 1:
        opcode := io.LITTLE-ENDIAN.uint16 packet 1
        if opcode == 0x200d:
          connect packet[10..16]
          continue
        // The commands for advertising.
        expect ([0x2006, 0x2008, 0x2009, 0x200a].contains opcode)
        received.add #[4, 14, 4, 1, packet[1], packet[2], 0]
        if opcode == 0x200a and packet[4] == 1: connect #[99, 2, 3, 4, 5, 0xc1] --role=1
      else:
        expect-equals 2 packet[0]
        handle := (io.LITTLE-ENDIAN.uint16 packet 1) & 0xfff
        links.completed this handle
        if packet[7] == 5:
          // Accepts the parameters that the peripheral asks for.
          links.incoming this handle #[6, 0, 5, 0, 0x13, packet[10], 2, 0, 0, 0] --start
          continue
        // The value of the only characteristic is the lowest byte of the address.
        response := servers_[handle].request packet[9..]
        if response:
          event := fixture.att-event response
          io.LITTLE-ENDIAN.put-uint16 event 1 (handle | 0x2000)
          received.add event
          servers_[handle].response-sent

  connect address/ByteArray --role/int=0 -> none:
    if role == 0: received.add #[4, 15, 4, 0, 1, 0x0d, 0x20]
    handle := 0x234 + servers_.size
    event := links.connected 1 handle
    event[4] = connection-status
    event[7] = role
    event.replace 9 address
    if connection-status == 0:
      database := attributes.Database.with-defaults
      database.add-service #[0xf0, 0xff]
      database.add-characteristic #[0xf1, 0xff] --read --value=#[address[0]]
      servers_[handle] = database.session
    received.add event

class Provider extends system-ble.BleServiceProvider:
  radios/List
  opens/int := 0
  constructor .radios: super
  open-transport -> transport.Transport: return radios[opens++]
  controller-idle-grace -> Duration?: return Duration --ms=100

with-provider radios/List [block] -> none:
  provider := Provider radios
  provider.install
  responders := radios.map: | radio/Radio |
    task::
      catch --unwind=(: it != "FAKE_CLOSED"): radio.run
  adapter := Adapter
  try:
    block.call provider adapter.central
  finally:
    radios.do: | radio/Radio | if radio.release: radio.release.set true
    adapter.close
    responders.do: it.cancel
    provider.uninstall

identifier peer/int -> ByteArray:
  // The type of the address, and then the address with the lowest byte first.
  return #[1, peer, 2, 3, 4, 5, 0xc1]

characteristic-of device/RemoteDevice -> RemoteCharacteristic:
  services := device.discover-services [BleUuid "fff0"]
  return (services[0].discover-characteristics [BleUuid "fff1"])[0]

test-two-connections:
  radio := Radio
  with-provider [radio]: | provider/Provider central/Central |
    a := central.connect (identifier 11)
    b := central.connect (identifier 22)
    value-a := characteristic-of a
    value-b := characteristic-of b
    3.repeat:
      expect-equals #[11] value-a.read
      expect-equals #[22] value-b.read
    // The controller of the original ESP32 has two connections.
    expect-throw "GATT_SERVICE_BUSY": central.connect (identifier 33)
    // Both work at the same time.
    results := Task.group [
      :: List 10: value-a.read[0],
      :: List 10: value-b.read[0],
    ]
    expect-equals (List 10 11) results[0]
    expect-equals (List 10 22) results[1]
    // The end of one connection leaves the other one alone and gives a new one room.
    a.close
    expect-equals #[22] value-b.read
    c := central.connect (identifier 33)
    expect-equals #[33] (characteristic-of c).read
    expect-equals #[22] value-b.read
    b.close
    c.close
    expect-equals 1 provider.opens

test-failed-second-connection:
  radio := Radio
  with-provider [radio]: | provider/Provider central/Central |
    a := central.connect (identifier 11)
    value := characteristic-of a
    // The controller refuses a second connection to the same peripheral.
    radio.connection-status = 0x0b
    expect-not-null (catch: central.connect (identifier 11))
    expect-equals #[11] value.read
    radio.connection-status = 0
    b := central.connect (identifier 22)
    expect-equals #[22] (characteristic-of b).read
    expect-equals #[11] value.read
    a.close
    b.close

test-connect-while-idle-controller-closes:
  first := Radio
  second := Radio
  with-provider [first, second]: | provider/Provider central/Central |
    first.release = monitor.Latch
    a := central.connect (identifier 11)
    a.close
    // The controller stays open for a moment, and then closes without a request.
    first.closing.get
    task::
      sleep --ms=50
      first.release.set true
    // Both connections wait for that.
    results := Task.group [
      :: central.connect (identifier 22),
      :: central.connect (identifier 33),
    ]
    results.values.do: | device/RemoteDevice |
      expect-equals (device.identifier as ByteArray)[1] (characteristic-of device).read[0]
      device.close
    expect-equals 2 provider.opens

/** Tests that central and peripheral sessions can use the same idle controller. */
test-change-of-role:
  radio := Radio
  with-provider [radio]: | provider/Provider central/Central |
    adapter := v2.Adapter
    server := v2.GattServer
    (server.add-service (v2.BleUuid "fff0")).add-characteristic (v2.BleUuid "fff1") --read --value=#[1]
    advertisement := v2.Advertisement --name="test"
    2.repeat: | round/int |
      peripheral := adapter.peripheral server --advertisement=advertisement
      connection := peripheral.accept
      // The roles can't be mixed.
      expect-throw "GATT_SERVICE_BUSY": central.connect (identifier 11)
      connection.close
      peripheral.close

      a := central.connect (identifier 11)
      b := central.connect (identifier 22)
      expect-equals #[11] (characteristic-of a).read
      expect-equals #[22] (characteristic-of b).read
      a.close
      b.close
    adapter.close
    expect-equals 1 provider.opens
