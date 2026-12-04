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

// Whether the firmware's configuration names a WiFi network (Kconfig
// TOIT_WIFI_INIT_AT_BOOT = "configured"). Nothing here is compiled without
// that option.

#include "top.h"

#if defined(TOIT_ESP32) && defined(CONFIG_TOIT_ENABLE_WIFI) && \
    (defined(CONFIG_TOIT_WIFI_INIT_AT_BOOT_ALWAYS) || defined(CONFIG_TOIT_WIFI_INIT_AT_BOOT_CONFIGURED))

#include <string.h>

#include "embedded_data.h"
#include "wifi_boot_esp32.h"

namespace toit {

// The configuration is the UBJSON map `toit tool firmware flash --config`
// stores in the firmware (firmware.config in Toit; the WiFi service reads
// firmware.config["wifi"]["wifi.ssid"], system/extensions/esp32/wifi.toit).
// The encoder (lib/encoding/ubjson.toit) writes a map key as its length
// ('U' 9 for "wifi.ssid") and the bytes, and a string value as 'S', its
// length and the bytes; so the SSID is configured if that key is followed
// by a non-empty string. A configuration stored later at run time
// (wifi.configure, the WiFi service's flash bucket) or a "wifi" system
// asset is not seen here: such a device initializes the driver at its first
// connect, as without the option.
bool wifi_configured_in_firmware() {
  const EmbeddedDataExtension* extension = EmbeddedData::extension();
  if (extension == null) return false;
  List<uint8> config = extension->config();
  static const uint8 KEY[] = { 'U', 9, 'w', 'i', 'f', 'i', '.', 's', 's', 'i', 'd', 'S' };
  const word key_length = sizeof(KEY);
  const uint8* data = config.data();
  const word length = config.length();
  for (word i = 0; i + key_length + 2 <= length; i++) {
    if (memcmp(data + i, KEY, key_length) != 0) continue;
    const uint8* value = data + i + key_length;
    word rest = length - i - key_length;
    switch (value[0]) {
      case 'U': return value[1] > 0;
      case 'i': return static_cast<int8>(value[1]) > 0;
      case 'I': return rest >= 3 && ((value[1] << 8) | value[2]) > 0 && value[1] < 0x80;
      default: return false;
    }
  }
  return false;
}

}  // namespace toit

#endif
