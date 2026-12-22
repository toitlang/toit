// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

// When a provider that limits repeated pairing counts an attempt, and what
// happens to the connection of a central that is refused.

import ble.implementation_.acl
import ble.implementation_.pairing-attempts as retry
import ble.implementation_.service.pairing as pairing
import ble.transport
import ble.v2 as ble
import expect show *
import monitor
import .ble-compat-multi-peripheral-test as multi
import .ble-fixture as fixture
import .ble-multilink-test as links
import .ble-security-test as wire

HANDLE ::= 0x234
VALUE ::= 16
// The peer's address type, then its address, as in $links.connected.
IDENTITY ::= #[1, 1, 2, 3, 4, 5, 6]

PAIRING-REQUEST ::= #[1, 3, 0, 9, 16, 0, 0]
REPEATED-ATTEMPTS ::= #[5, 9]

main:
  with-timeout --ms=10_000:
    connect-only
    refused
    failed

class Provider extends multi.TwoProvider with pairing.Support:
  radios/monitor.Channel ::= monitor.Channel 8
  attempts/retry.Attempts

  constructor .attempts:
    super

  peripheral-session-limit -> int: return 1
  pairing-io-capability -> int?: return 3
  pairing-attempts_ -> retry.Attempts: return attempts

  open-transport -> transport.Transport:
    result := fixture.FakeTransport
    radios.send result
    return result

/** Serves $count connections of one central, each of which $radio-block ends. */
serve attempts/retry.Attempts count/int radio-block/Lambda -> none:
  provider := Provider attempts
  provider.install
  done := monitor.Latch
  responder := task::
    failure := catch --trace:
      count.repeat:
        radio/fixture.FakeTransport := provider.radios.receive
        fixture.initialize-replies radio
        while true:
          packet/ByteArray := radio.sent.take
          radio.received.add #[4, 0x0e, 4, 1, packet[1], packet[2], 0]
          if packet[1] == 0x0a: break
        radio.received.add (multi.connected 1 HANDLE)
        fixture.reply radio #[1, 0x0a, 0x20, 1, 0] #[]
        multi.link-setup radio HANDLE
        radio-block.call radio
        // The host left the connection alone until the central leaves.
        expect (not radio.closed)
        links.ended radio HANDLE
    done.set failure
  adapter := ble.Adapter
  try:
    server := ble.GattServer
    service := server.add-service (ble.BleUuid "fff0")
    service.add-characteristic (ble.BleUuid "fff1") --read --value=#[42]
    peripheral := adapter.peripheral server --advertisement=(ble.Advertisement --name="T")
    count.repeat:
      connection := peripheral.accept
      reason := connection.wait-closed
      expect-equals 0x13 reason.code
      connection.close
    expect-null done.get
  finally:
    responder.cancel
    adapter.close
    provider.uninstall

read-value radio/fixture.FakeTransport -> none:
  multi.att-in radio HANDLE #[0x0a, VALUE, 0]
  multi.att-out radio HANDLE #[0x0b, 42]

pair radio/fixture.FakeTransport -> ByteArray:
  wire.send-smp radio [PAIRING-REQUEST]
  return wire.take-smp radio (acl.Reassembler HANDLE --limit=65)

/** A central that connects without pairing did not fail to pair. */
connect-only:
  attempts := retry.Attempts --minimum=(Duration --s=10)
  serve attempts 3:: | radio | read-value radio
  attempts.with-attempt IDENTITY: null

/** A refused central keeps its connection, and can pair after the delay. */
refused:
  attempts := retry.Attempts --minimum=(Duration --ms=300)
  expect-throw "FAILED": attempts.with-attempt IDENTITY: throw "FAILED"
  serve attempts 1:: | radio |
    expect-equals REPEATED-ATTEMPTS (pair radio)
    read-value radio
    sleep --ms=300
    response := pair radio
    expect-equals 2 response[0]

/** Leaving after pairing started counts as a failure. */
failed:
  attempts := retry.Attempts --minimum=(Duration --s=10)
  serve attempts 1:: | radio | expect-equals 2 (pair radio)[0]
  expect-throw "SMP_REPEATED_ATTEMPTS": attempts.with-attempt IDENTITY: null
