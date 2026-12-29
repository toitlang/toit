// Copyright (C) 2026 Toit contributors.
//
// This library is free software; you can redistribute it and/or
// modify it under the terms of the GNU Lesser General Public
// License as published by the Free Software Foundation; version
// 2.1 only.
//
// This library is distributed in the hope that it will be useful,
// but WITHOUT ANY WARRANTY; without even the implied warranty of
// MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the GNU
// Lesser General Public License for more details.
//
// The license can be found in the file `LICENSE` in the top level
// directory of this repository.

/**
Installable trusted provider container for the sandbox I2C service
  (experimental).
*/

import encoding.json
import encoding.tison
import i2c
import system.assets

import .i2c-service

main arguments:
  config := arguments is Map ? arguments : ((asset_ "i2c") or {:})
  if config is not Map: config = {:}
  hw := PhysicalI2cHardware
  raw-buses := config.get "buses"
  if raw-buses is Map:
    (raw-buses as Map).do: | bus-key bus-cfg |
      bus-id := bus-key is int ? bus-key : int.parse "$bus-key"
      if bus-cfg is Map:
        cfg := bus-cfg as Map
        bus := i2c.Bus
            --sda=cfg["sda"]
            --scl=cfg["scl"]
            --frequency=(cfg.get "frequency" --if-absent=: i2c.DEFAULT-FREQUENCY)
        hw.add-bus bus-id bus
  // The policies are keyed by image id (a group id names another container
  // after a reboot): {"<image id>": {"<bus>": [<address>, ...]}}. The
  // provider refuses any other key.
  raw-policies := config.get "policies"
  policies := {:}
  if raw-policies is Map:
    (raw-policies as Map).do: | id raw-map |
      if raw-map is not Map: throw "INVALID_ARGUMENT"
      bus-map := {:}
      (raw-map as Map).do: | bus-key addrs |
        bus-id := bus-key is int ? bus-key : int.parse "$bus-key"
        bus-map[bus-id] = addrs
      policies[id] = bus-map
  provider := SandboxI2cProvider --hardware=hw --policies=policies
  provider.install
  while true: sleep --ms=1_000_000

asset_ name/string -> any:
  catch:
    value := assets.decode.get name
    if value is not ByteArray: return value
    tison-value := null
    exception := catch: tison-value = tison.decode value
    if not exception: return tison-value
    return json.decode value
  return null
