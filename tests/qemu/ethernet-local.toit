// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import esp32.net.ethernet-tcpip show EthernetServiceProvider
import .ethernet show exercise

main:
  provider := EthernetServiceProvider.mac-openeth
  provider.install
  try:
    exercise
  finally:
    provider.uninstall
  print "ETHERNET-DONE"
