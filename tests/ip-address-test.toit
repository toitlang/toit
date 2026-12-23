// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import net

main:
  address := net.IpAddress.parse "192.168.1.2"
  expect-equals #[192, 168, 1, 2] address.raw
  expect-equals "192.168.1.2" address.stringify

  ["1.2.3", "1.2.3.4.5", "1.2.3.256", "1.2.3.-1"].do: | bad |
    expect-throw "BAD_FORMAT": net.IpAddress.parse bad

  expect address == (net.IpAddress #[192, 168, 1, 2])
  expect-not address == (net.IpAddress #[192, 168, 1, 3])
  expect-not address == "192.168.1.2"
