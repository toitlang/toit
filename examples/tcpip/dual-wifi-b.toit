// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the examples/LICENSE file.

import .dual-wifi-common show *
import .wifi-test-config show WifiConfig

main:
  run-test --side="B":
    config := DualWifiConfig
    station := TestStation.open config.a
    try:
      print "DUAL_STA_READY side=B"
      exercise-dual station config.b
      print "DUAL_AP_CLOSED side=B"
      station.exchange --phase="B_AP_CLOSED" --station="B-STA" --ap="A-AP"
      print "DUAL_ORIGINAL_LINK_OK side=B after=B_AP_CLOSED"
      receive-udp station.messages --expected="A_STA_CLOSED" --from=AP-ADDRESS
      station.exchange --phase="A_STA_CLOSED" --station="B-STA" --ap="A-AP"
      print "DUAL_ORIGINAL_LINK_OK side=B after=A_STA_CLOSED"
      send-udp station.messages AP-ADDRESS "B_TESTS_COMPLETE"
      sleep --ms=200  // Give the final datagram time to leave before closing the radio.
    finally:
      station.close

exercise-dual station/TestStation config/WifiConfig -> none:
  ap := TestAp.open config
  try:
    print "DUAL_AP_READY side=B port=$PORT channel=$CHANNEL"
    send-udp station.messages AP-ADDRESS "B_AP_READY"
    receive-udp station.messages --expected="A_AP_READY_ACK" --from=AP-ADDRESS
    ap.exchange --phase="BOTH_WIFI" --station="A-STA" --ap="B-AP"
    station.exchange --phase="BOTH_WIFI" --station="B-STA" --ap="A-AP"
    print "DUAL_BOTH_WIFI_OK side=B"
    exercise-espnow station ap
  finally:
    ap.close

exercise-espnow station/TestStation ap/TestAp -> none:
  service := open-espnow
  try:
    print "DUAL_ESPNOW_READY side=B"
    send-udp station.messages AP-ADDRESS "B_ESPNOW_READY"
    receive-udp station.messages --expected="A_ESPNOW_READY" --from=AP-ADDRESS
    with-timeout --ms=10_000:
      send-espnow service "DUAL_ESPNOW_B_HELLO"
      receive-espnow service --expected="DUAL_ESPNOW_A_REPLY"
      send-espnow service "DUAL_ESPNOW_B_ACK"
    ap.exchange --phase="ESPNOW_ACTIVE" --station="A-STA" --ap="B-AP"
    station.exchange --phase="ESPNOW_ACTIVE" --station="B-STA" --ap="A-AP"
    print "DUAL_ESPNOW_OK side=B"
  finally:
    service.close
