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
Installable trusted provider container for the sandbox GPIO service
  (experimental).
*/

import encoding.json
import encoding.tison
import system.assets

import .gpio-service

main arguments:
  config := arguments is Map ? arguments : ((asset_ "gpio") or {:})
  if config is not Map: config = {:}
  raw-policies := config.get "policies"
  policies := {:}
  if raw-policies is Map:
    (raw-policies as Map).do: | gid-key raw-pins |
      gid := gid-key is int ? gid-key : int.parse "$gid-key"
      if raw-pins is Map:
        pin-map := {:}
        (raw-pins as Map).do: | pin-key mode |
          pin := pin-key is int ? pin-key : int.parse "$pin-key"
          pin-map[pin] = mode is PinGrant ? mode : PinGrant.from-mode "$mode"
        policies[gid] = pin-map
  provider := SandboxGpioProvider --policies=policies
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
