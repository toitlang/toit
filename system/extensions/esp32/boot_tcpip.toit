// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by the GNU Lesser General Public License
// version 2.1, found in the LICENSE file in the repository root.

// System entry point for firmware that uses the Toit TCP/IP stack instead
// of lwIP. Select it with CONFIG_TOIT_SYSTEM_SOURCE; see
// toolchains/idf/sdkconfig.tcpip.defaults.

import net.tcpip.memory-guard show heap-limit_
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
Bounds the system process heap, including the buffers of the sockets.

The Toit stack allocates per segment, and garbage must not take the memory
  that the Wi-Fi driver needs. The GC target (see $WifiBudget_) takes care of
  that. This bound is for live data, and the device restarts when the system
  process needs more. It therefore only reserves some memory for the driver
  and the applications.
*/
SYSTEM-HEAP-LIMIT-MIN ::= 32 * 1024
SYSTEM-HEAP-RESERVE ::= 64 * 1024

system-heap-limit -> int:
  free := (system.process-stats)[system.STATS-INDEX-SYSTEM-FREE-MEMORY]
  return max SYSTEM-HEAP-LIMIT-MIN (max (free / 2) (free - SYSTEM-HEAP-RESERVE))

main:
  boot-system:
    (RawWifiServiceProvider).install

/** Installs the selected providers after storage is ready and before booting apps. */
boot-system [install-providers]:
  limit := system-heap-limit
  set-max-heap-size_ limit
  heap-limit_ = limit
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
