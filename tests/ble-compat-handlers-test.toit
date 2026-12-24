// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

// Request handlers and advertising of the `ble` package's peripheral on the
// Toit host, when centrals come and go, and when handlers stop.

import ble show *
import expect show *
import monitor
import .ble-compat-multi-peripheral-test as multi
import .ble-fixture as fixture
import .ble-multilink-test as links
import .ble-peripheral-test as peripheral

INPUT ::= 16
ECHO ::= 18

FLAGS ::= Advertisement
    --flags=(BLE-ADVERTISE-FLAGS-GENERAL-DISCOVERY | BLE-ADVERTISE-FLAGS-BREDR-UNSUPPORTED)

main:
  with-timeout --ms=60_000:
    reconnect
    read-handler-throws
    read-handler-is-slow
    write-handler-stops
    advertising-fails

with-peripheral radio-block/Lambda [block]:
  provider := multi.TwoProvider
  provider.install
  error := monitor.Latch
  adapter/Adapter? := null
  responder := task::
    failure := catch --trace:
      fixture.initialize-replies provider.radio
      radio-block.call provider.radio
    error.set failure
  try:
    adapter = Adapter
    peripheral := adapter.peripheral
    service := peripheral.add-service (BleUuid "fff0")
    input := service.add-write-only-characteristic (BleUuid "fff1") --requires-response
    echo := service.add-notification-characteristic (BleUuid "fff2")
    peripheral.deploy
    peripheral.start-advertise FLAGS --allow-connections --interval=(Duration --ms=100)
    block.call input echo
    expect-null error.get
  finally:
    responder.cancel
    if adapter: adapter.close
    provider.uninstall

connect radio/fixture.FakeTransport peer/int handle/int:
  radio.received.add (multi.connected peer handle)
  peripheral.reply radio 0x200a #[0]
  multi.link-setup radio handle

read radio/fixture.FakeTransport handle/int -> ByteArray:
  multi.att-in radio handle #[0x0a, ECHO, 0]
  return response radio handle

write radio/fixture.FakeTransport handle/int value/int -> ByteArray:
  multi.att-in radio handle #[0x12, INPUT, 0, value]
  return response radio handle

response radio/fixture.FakeTransport handle/int -> ByteArray:
  packet/ByteArray := radio.sent.take
  links.completed radio handle
  return packet[9..]

/** The handlers serve the next central after the last one left. */
reconnect:
  written := []
  with-peripheral
      :: | radio |
        peripheral.setup radio
        connect radio 1 0x234
        peripheral.setup radio
        expect-equals #[0x0b, 42] (read radio 0x234)
        expect-equals #[0x13] (write radio 0x234 1)
        links.ended radio 0x234
        sleep --ms=50
        connect radio 2 0x235
        peripheral.setup radio
        expect-equals #[0x0b, 42] (read radio 0x235)
        expect-equals #[0x13] (write radio 0x235 2)
        sleep --ms=50
      : | input echo |
        readers := task:: echo.handle-read-request: #[42]
        writers := task:: input.handle-write-request: written.add it
        sleep --ms=1
  expect-equals [#[1], #[2]] written

/** A failing handler refuses its request, and does not block later ones. */
read-handler-throws:
  with-peripheral
      :: | radio |
        peripheral.setup radio
        connect radio 1 0x234
        peripheral.setup radio
        sleep --ms=20
        start := Time.monotonic-us
        expect-equals #[0x01, 0x0a, ECHO, 0, 0x0e] (read radio 0x234)
        expect (Time.monotonic-us - start) < 1_000_000
        sleep --ms=20
        expect-equals #[0x0b, 42] (read radio 0x234)
        expect-equals #[0x13] (write radio 0x234 1)
      : | input echo |
        expect-throw "SENSOR_FAILED":
          echo.handle-read-request: throw "SENSOR_FAILED"
        task:: echo.handle-read-request: #[42]
        expect-equals #[1] input.read

/** A handler that never returns costs its own request, not the link. */
read-handler-is-slow:
  with-peripheral
      :: | radio |
        peripheral.setup radio
        connect radio 1 0x234
        peripheral.setup radio
        sleep --ms=20
        expect-equals #[0x01, 0x0a, ECHO, 0, 0x0e] (read radio 0x234)
        expect-equals #[0x13] (write radio 0x234 1)
      : | input echo |
        handler := task:: echo.handle-read-request --timeout-ms=200: (monitor.Latch).get
        expect-equals #[1] input.read
        handler.cancel

/** A handler that leaves its loop accepted the write, and nobody sees the value twice. */
write-handler-stops:
  with-peripheral
      :: | radio |
        peripheral.setup radio
        connect radio 1 0x234
        peripheral.setup radio
        sleep --ms=20
        expect-equals #[0x13] (write radio 0x234 1)
        expect-equals #[0x13] (write radio 0x234 2)
      : | input echo |
        while true:
          input.handle-write-request: | value/ByteArray |
            expect-equals #[1] value
            break
        expect-equals #[2] input.read

/** An error that prevents advertising reaches the caller. */
advertising-fails:
  provider := multi.TwoProvider
  provider.install
  adapter := Adapter
  try:
    peripheral := adapter.peripheral
    service := peripheral.add-service (BleUuid "fff0")
    // More attributes than the provider allows.
    130.repeat:
      uuid := ByteArray 16 --initial=it
      service.add-notification-characteristic (BleUuid uuid)
    peripheral.deploy
    error := catch:
      peripheral.start-advertise FLAGS --allow-connections --interval=(Duration --ms=100)
    expect-not-null error
  finally:
    adapter.close
    provider.uninstall
