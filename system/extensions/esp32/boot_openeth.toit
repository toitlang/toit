// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by the GNU Lesser General Public License
// version 2.1, found in the LICENSE file in the repository root.

import esp32.net.ethernet-tcpip show EthernetServiceProvider
import .boot-tcpip show boot-system

main:
  boot-system:
    (EthernetServiceProvider.mac-openeth).install
