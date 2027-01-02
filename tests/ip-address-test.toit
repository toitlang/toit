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

  // Both 'parse' and 'is-valid' must reject these.
  ["", ".", "1.2.3.", ".1.2.3", "1..2.3", "1.2.3.999", "1.2.3.456789", "1.2.3.4 ", "+1.2.3.4",
      "1_0.2.3.4", "a.b.c.d", "example.com", "1.2.3.4\u{e9}"].do: | bad |
    expect-throw "BAD_FORMAT": net.IpAddress.parse bad
    expect-not (net.IpAddress.is-valid bad --accept-ipv6)
  ["0.0.0.0", "255.255.255.255", "10.0.200.9"].do: | good |
    expect (net.IpAddress.is-valid good)
    expect-equals good (net.IpAddress.parse good).stringify
  ["1.2.3.256", "1.2.3.01", "256.1.1.1", "01.2.3.4", "::1"].do:
    expect-not (net.IpAddress.is-valid it)
  expect-not (net.IpAddress.is-valid "1.2.3.4" --no-accept-ipv4 --accept-ipv6)

  test-ipv6

  expect address == (net.IpAddress #[192, 168, 1, 2])
  expect-not address == (net.IpAddress #[192, 168, 1, 3])
  expect-not address == "192.168.1.2"

test-ipv6:
  {
    "::": "0:0:0:0:0:0:0:0",
    "::1": "0:0:0:0:0:0:0:1",
    "1::": "1:0:0:0:0:0:0:0",
    "2001:db8::1234:5678": "2001:db8:0:0:0:0:1234:5678",
    "2001:DB8:0:0:8:800:200c:417A": "2001:db8:0:0:8:800:200c:417a",
    "1:2:3:4:5:6:7::": "1:2:3:4:5:6:7:0",
    "::2:3:4:5:6:7:8": "0:2:3:4:5:6:7:8",
    "::ffff:192.168.1.2": "0:0:0:0:0:ffff:c0a8:102",
    "1:2:3:4:5:6:1.2.3.4": "1:2:3:4:5:6:102:304",
  }.do: | text/string expected/string |
    expect (net.IpAddress.is-valid text --accept-ipv6)
    address := net.IpAddress.parse text
    expect address.is-ipv6
    expect-equals expected address.stringify
    expect-equals address (net.IpAddress.parse expected)

  [":", ":::", ":1", "1:", ":1::2", "1::2:", "1:::2", "1::2::3", "1:2:3:4:5:6:7", "1:2:3:4:5:6:7:8:9",
      ":1:2:3:4:5:6:7:8", "1:2:3:4:5:6:7:8::", "1:2:3:4::5:6:7:8", "12345::", "g::", "::1%eth0", "[::1]",
      "::1.2.3", "::1.2.3.4:5", "1:2:3:4:5:6:7:1.2.3.4", "::1.2.3.256"].do: | bad |
    expect-not (net.IpAddress.is-valid bad --accept-ipv6)
    expect-throw "BAD_FORMAT": net.IpAddress.parse bad
