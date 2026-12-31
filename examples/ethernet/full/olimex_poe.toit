// Copyright (C) 2023 Toitware ApS.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the examples/LICENSE file.

/**
Example of a custom Ethernet service provider for the ESP32.

The Olimex PoE board has a power pin that needs to be turned on before the
  Ethernet chip can be used. This example shows how to create a custom
  Ethernet service provider that turns on the power pin before connecting
  and turns it off again when the module is closed.

This program should be installed as separate container. For example with
  `jag container install eth eth.toit`.

The pins are configured for the Olimex ESP32-POE board. The ESP32 generates the
  clock for the Ethernet chip and outputs it on GPIO 17 (WROOM). Boards with a
  WROVER module need GPIO 0.
*/

import gpio
import esp32.net.ethernet as esp32

class OlimexPoeProvider extends esp32.EthernetServiceProvider:
  power_/gpio.Pin? := null

  constructor:
    super.mac-esp32
        --phy-chip=esp32.PHY-CHIP-LAN8720
        --phy-address=0
        --mac-mdc=23
        --mac-mdio=18
        --mac-clock-out=17

  on-module-opened module:
    super module
    power_ = gpio.Pin --output 12
    power_.set 1

  on-module-closed module:
    if power_:
      power_.close
      power_ = null
    super module
