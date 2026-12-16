// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by the GNU Lesser General Public License
// version 2.1, found in the LICENSE file in the repository root.

// System entry point for firmware that uses the Toit TCP/IP stack instead
// of lwIP. Select it with CONFIG_TOIT_SYSTEM_SOURCE; see
// toolchains/idf/sdkconfig.tcpip.defaults.

import system

import .boot show SystemImage
import .firmware
import .storage show StorageServiceProviderEsp32
import .wifi-tcpip

import ...boot
import ...containers
import ...flash.registry
import ...services

/**
Bounds for the system process heap. The Toit stack allocates per segment,
  and without a bound the heap only collects when it has doubled, leaving
  too little malloc memory for the Wi-Fi driver's buffers. The bound is
  derived from the memory free at boot so that small targets (ESP32-S2)
  collect earlier.
*/
SYSTEM-HEAP-LIMIT-MIN ::= 32 * 1024
SYSTEM-HEAP-LIMIT-MAX ::= 64 * 1024

system-heap-limit -> int:
  free := (system.process-stats)[system.STATS-INDEX-SYSTEM-FREE-MEMORY]
  return max SYSTEM-HEAP-LIMIT-MIN (min SYSTEM-HEAP-LIMIT-MAX (free / 2))

main:
  boot-system:
    (RawWifiServiceProvider).install

/** Installs the selected providers after storage is ready and before booting apps. */
boot-system [install-providers]:
  limit := system-heap-limit
  set-max-heap-size_ limit
  set-gc-target_ WifiBudget_.NORMAL.gc-target
  registry ::= FlashRegistry.scan
  service-manager ::= SystemServiceManager
  (FirmwareServiceProvider).install
  (StorageServiceProviderEsp32 registry).install
  install-providers.call
  container-manager := ContainerManager registry service-manager
  system-image := SystemImage container-manager
  container-manager.register-system-image system-image
  exit (boot container-manager)
