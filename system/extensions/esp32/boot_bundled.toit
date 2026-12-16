// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by the GNU Lesser General Public License
// version 2.1, found in the LICENSE file in the repository root.

// For applications that open the raw Wi-Fi interface in their own process.
// Other containers cannot obtain a system Wi-Fi service in this image.
import .boot-tcpip show boot-system

main:
  boot-system --no-wifi
