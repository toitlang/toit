// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the examples/LICENSE file.

import net.wifi

import .dual-wifi-common show *
import .wifi-test-config show WifiConfig

main:
  run-test --side="A":
    config := DualWifiConfig
    ap := TestAp.open config.a
    try:
      print "DUAL_AP_READY side=A port=$PORT channel=$CHANNEL"
      peer := receive-udp ap.messages --expected="B_AP_READY"
      // Scanning borrows the idle station interface while the AP stays up.
      wifi.scan #[CHANNEL]
      send-udp ap.messages peer "A_AP_READY_ACK"
      print "DUAL_PEER_AP_READY side=A"
      exercise-dual ap config.b
      print "DUAL_STA_CLOSED side=A"
      send-udp ap.messages peer "A_STA_CLOSED"
      ap.exchange --phase="A_STA_CLOSED" --station="B-STA" --ap="A-AP"
      print "DUAL_ORIGINAL_LINK_OK side=A after=A_STA_CLOSED"
      receive-udp ap.messages --expected="B_TESTS_COMPLETE" --from=peer
    finally:
      ap.close

exercise-dual ap/TestAp peer-config/WifiConfig -> none:
  station := TestStation.open peer-config
  try:
    print "DUAL_STA_READY side=A"
    station.exchange --phase="BOTH_WIFI" --station="A-STA" --ap="B-AP"
    ap.exchange --phase="BOTH_WIFI" --station="B-STA" --ap="A-AP"
    print "DUAL_BOTH_WIFI_OK side=A"
    exercise-espnow ap station
    ap.exchange --phase="B_AP_CLOSED" --station="B-STA" --ap="A-AP"
    print "DUAL_ORIGINAL_LINK_OK side=A after=B_AP_CLOSED"
  finally:
    station.close

exercise-espnow ap/TestAp station/TestStation -> none:
  service := open-espnow --channel=0
  try:
    print "DUAL_ESPNOW_READY side=A"
    peer := receive-udp ap.messages --expected="B_ESPNOW_READY"
    send-udp ap.messages peer "A_ESPNOW_READY"
    with-timeout --ms=10_000:
      sender := receive-espnow service --expected="DUAL_ESPNOW_B_HELLO"
      send-espnow service "DUAL_ESPNOW_A_REPLY"
      ack := receive-espnow service --expected="DUAL_ESPNOW_B_ACK"
      if ack != sender: throw "ESP-NOW sender changed"
    station.exchange --phase="ESPNOW_ACTIVE" --station="A-STA" --ap="B-AP"
    ap.exchange --phase="ESPNOW_ACTIVE" --station="B-STA" --ap="A-AP"
    print "DUAL_ESPNOW_OK side=A"
  finally:
    service.close
