// Copyright (C) 2023 Toitware ApS.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the examples/LICENSE file.

/**
Example of using the ESP32 Ethernet driver.

The pins are configured for the Olimex ESP32-POE board. The ESP32 generates the
  clock for the Ethernet chip and outputs it on GPIO 17 (WROOM). Boards with a
  WROVER module need GPIO 0.
*/
import gpio
import net
import net.ethernet
import esp32.net.ethernet as esp32

main:
  power := gpio.Pin --output 12
  power.set 1
  provider := esp32.EthernetServiceProvider.mac-esp32
      --phy-chip=esp32.PHY-CHIP-LAN8720
      --phy-address=0
      --mac-mdc=23
      --mac-mdio=18
      --mac-clock-out=17
  provider.install
  network := ethernet.open
  use network
  network.close
  provider.uninstall
  power.close

use network/net.Client:
  // Use the network.
