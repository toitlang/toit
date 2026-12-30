// Copyright (C) 2020 Toitware ApS. All rights reserved.
// Use of this source code is governed by an MIT-style license that can be
// found in the lib/LICENSE file.

import .checksum
import .ec

export *

/**
Cryptographic functions.
*/

/**
Generates a byte array of the given $size filled with cryptographically strong
  random bytes.

# Advanced

Uses the VM's global entropy mixer (backed by Mbed TLS entropy collection),
  which combines the platform's hardware or OS entropy sources with any
  additional entropy collected by the VM.

On the ESP32, the hardware RNG requires the RF subsystem (WiFi or Bluetooth)
  or the SAR ADC entropy source to be active for full hardware entropy.
*/
random --size/int -> ByteArray:
  #primitive.crypto-random.random
