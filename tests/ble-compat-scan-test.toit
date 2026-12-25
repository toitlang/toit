// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

// Scanning through the `ble` package: the identifier of a device has the same
// bytes as with NimBLE, since programs store identifiers.

import ble show *
import expect show *
import monitor
import .ble-fixture as fixture
import .ble-next-scan-test show Provider REPORT

main:
  with-timeout --ms=10_000:
    provider := Provider
    provider.install
    ended := monitor.Latch
    responder := task::
      try:
        radio := provider.radio
        fixture.initialize-replies radio
        fixture.reply radio #[1, 11, 32, 7, 0, 16, 0, 16, 0, 0, 0] #[]
        fixture.reply radio #[1, 12, 32, 2, 1, 0] #[]
        radio.received.add REPORT
        fixture.reply radio #[1, 12, 32, 2, 0, 0] #[]
      finally:
        critical-do --no-respect-deadline: ended.set true
    adapter := Adapter
    try:
      devices := []
      adapter.central.scan --duration=(Duration --ms=500): | device/RemoteScannedDevice |
        devices.add device
      expect-equals 1 devices.size
      device/RemoteScannedDevice := devices.first
      expect-equals #[1, 6, 5, 4, 3, 2, 1] device.identifier
      expect-equals #[6, 5, 4, 3, 2, 1] device.address-bytes
      expect-equals 1 device.address-type
      ended.get
    finally:
      adapter.close
      responder.cancel
      provider.uninstall
