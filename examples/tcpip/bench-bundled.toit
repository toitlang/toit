// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the examples/LICENSE file.

import net.wifi as wifi

import ...system.extensions.esp32.wifi-tcpip show RawWifiServiceProvider WifiConfiguration_ WifiBudget_
import .bench-device show peer-address run-benchmark
import .wifi-test-config show WifiConfig load-wifi-config

main:
  config := load-wifi-config
  credentials := WifiConfig config
  peer := peer-address (config.get "PEER_IPV4")
  wifi-config := {
    wifi.CONFIG-SSID: credentials.ssid,
    wifi.CONFIG-PASSWORD: credentials.password,
  }
  provider := RawWifiServiceProvider
  set-gc-target_ WifiBudget_.NORMAL.gc-target
  network := provider.open-network (WifiConfiguration_ wifi-config --no-ap)
  try:
    ap := provider.ap-info network
    print "BENCH_RADIO channel=$ap[wifi.WIFI-SCAN-CHANNEL_] rssi=$ap[wifi.WIFI-SCAN-RSSI_]"
    run-benchmark network peer
        --large=((config.get "LARGE_TRANSFER") == true)
        --extended=((config.get "EXTENDED") == true)
  finally: | is-exception _ |
    if is-exception: network.close
