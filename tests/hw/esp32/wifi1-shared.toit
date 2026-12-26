// Copyright (C) 2025 Toit contributors
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

/**
Tests some WiFi functionality

Uses the UART to communicate between the two devices.
*/

import esp32
import expect show *
import gpio
import monitor
import net
import net.wifi
import uart

import .test
import .variants

RX1 ::= Variant.CURRENT.board-connection-pin1
TX1 ::= Variant.CURRENT.board-connection-pin2
RX2 ::= Variant.CURRENT.board-connection-pin2
TX2 ::= Variant.CURRENT.board-connection-pin1
BAUD-RATE ::= 115200

SSID ::= "test-wifi-scan"

PORT ::= 7017

MAX-RETRIES ::= 4
RETRY-WAIT ::= 500
AP-SETTLE-TIME-MS ::= 500

// TODO(florian): don't use hardcoded IP.
SOFTAP-ADDRESS ::= "200.200.200.1"

class Config:
  is-encrypted/bool
  channel/int

  constructor --.is-encrypted --.channel:

  name -> string:
    return "test-$(is-encrypted ? "encrypted" : "unencrypted")-$(channel)"

  ssid -> string:
    return "$SSID-$channel-$(is-encrypted ? "X" : "")"

  password -> string:
    return is-encrypted ? "password" : ""

CONFIGS-TO-TEST ::= [
  Config --is-encrypted=false --channel=1,
  // 11 is the max channel for "world safe mode".
  // In Japan, the max channel would go up to 14, but we can't test that
  Config --is-encrypted=false --channel=11,
  Config --is-encrypted=true --channel=1,
]

main-board1:
  run-test: test-board1

contains-ssid access-points/List ssid/string:
  return access-points.any: | ap/wifi.AccessPoint | ap.ssid == ssid

describe-test-access-points access-points/List -> string:
  test-access-points := access-points.filter: | ap/wifi.AccessPoint |
    ap.ssid.starts-with SSID
  if test-access-points.is-empty: return "none"
  return (test-access-points.map: | ap/wifi.AccessPoint |
    "$(ap.ssid) channel=$(ap.channel) rssi=$(ap.rssi)"
  ).join ", "

test-board1:
  port := uart.Port --tx=TX1 --rx=RX1 --baud-rate=BAUD-RATE
  CONFIGS-TO-TEST.do: | config/Config |
    // Wait for board 2 to be ready.
    expect-equals 'x' port.in.read-byte

    for i := 0; i < MAX-RETRIES; i++:
      scanned := wifi.scan #[config.channel]
      print "Scan $(i + 1)/$MAX-RETRIES for $(config.ssid) on channel $(config.channel): $(describe-test-access-points scanned)"
      if i < MAX-RETRIES - 1 and not contains-ssid scanned config.ssid:
        print "Waiting for WiFi access point $config.ssid"
        sleep --ms=RETRY-WAIT
        continue
      expect (contains-ssid scanned config.ssid)
      other-channel := config.channel == 1 ? 5 : 1
      scanned = wifi.scan #[other-channel]
      print "Opposite-channel scan on $other-channel: $(describe-test-access-points scanned)"
      expect-not (contains-ssid scanned config.ssid)

    // Connect to the other board.
    network/net.Client? := null
    for i := 0; i < MAX-RETRIES; i++:
      catch --trace:
        network = wifi.open --ssid=config.ssid --password=config.password
        break
      if i == MAX-RETRIES - 1:
        throw "Failed to connect"
      sleep --ms=RETRY-WAIT
    print "Connected"
    test-wifi-time
    socket := network.tcp-connect SOFTAP-ADDRESS PORT
    print "Sending 'ok'"
    socket.out.write "ok" --flush
    // Writing queues the TCP data. Keep WiFi running until the other board
    // confirms receipt, rather than disconnecting with data still in flight.
    expect-equals 'd' port.in.read-byte
    socket.close
    network.close

/** Tests that the clock of the access point runs as fast as the one of this device. */
test-wifi-time:
  read-time := :
    esp32.wifi-time: | wifi-us/int local-us/int duration-us/int |
      expect 0 <= duration-us < 10_000
      [wifi-us, local-us]
  first/List := read-time.call
  // The device learns the time from a beacon.
  for i := 0; first[0] == 0 and i < 50; i++:
    sleep --ms=100
    first = read-time.call
  expect first[0] > 0
  sleep --ms=500
  second/List := read-time.call
  print "Time of the access point: $second[0], drift: $((second[0] - first[0]) - (second[1] - first[1])) us"
  expect ((second[0] - first[0]) - (second[1] - first[1])).abs < 500

main-board2:
  run-test: test-board2

test-board2:
  port := uart.Port --tx=TX2 --rx=RX2 --baud-rate=BAUD-RATE
  CONFIGS-TO-TEST.do: | config/Config |
    network-ap := wifi.establish
        --name=config.name
        --ssid=config.ssid
        --password=config.password
        --channel=config.channel
    print "established"
    server-socket := network-ap.tcp-listen PORT
    // Give the AP time to emit beacons before asking the other board to scan.
    sleep --ms=AP-SETTLE-TIME-MS
    port.out.write "x" --flush  // Ready to receive.
    socket := server-socket.accept
    received := socket.in.read
    print "received: $received"
    expect-equals #['o', 'k'] received
    port.out.write "d" --flush
    socket.close
    server-socket.close
    network-ap.close
