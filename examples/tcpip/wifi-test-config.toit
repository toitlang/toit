// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the examples/LICENSE file.

import encoding.tison
import system.assets

load-wifi-config -> Map:
  data := assets.decode.get "wifi"
  if not data: throw "Missing wifi configuration asset"
  config := tison.decode data
  if config is not Map: throw "Invalid wifi configuration"
  return config

class WifiConfig:
  ssid/string
  password/string

  constructor config/Map --ssid-key/string="TEST_SSID" --password-key/string="TEST_PASSWORD":
    test-ssid := config.get ssid-key
    test-password := config.get password-key
    if test-ssid is not string or test-ssid.byte-size < 1 or test-ssid.byte-size > 32:
      throw "$ssid-key must be 1 to 32 bytes"
    if test-password is not string or test-password.byte-size < 8 or test-password.byte-size > 63:
      throw "$password-key must be 8 to 63 bytes"
    ssid = test-ssid
    password = test-password
