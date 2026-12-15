// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import net show IpAddress
import net.modules.dns as dns
import net.udp as udp

class NoUdp implements udp.Interface:
  udp-open -> udp.Socket:
    throw "UNEXPECTED_DNS_QUERY"

  udp-open --port/int? -> udp.Socket:
    throw "UNEXPECTED_DNS_QUERY"

main:
  test-ipv4
  test-ipv6
  test-malformed-ipv6
  test-dns-literals

test-ipv4:
  address := IpAddress.parse "127.0.0.1"
  expect-not address.is-ipv6
  expect-equals #[127, 0, 0, 1] address.raw
  expect-equals "127.0.0.1" address.stringify
  expect (IpAddress.is-valid "127.0.0.1")
  expect-not (IpAddress.is-valid "127.0.0.1" --no-accept-ipv4 --accept-ipv6)
  expect-not (IpAddress.is-valid "127.0.000.1")
  expect-not (IpAddress.is-valid "127.0.0.01")
  expect-not (IpAddress.is-valid "127.0.0.256")
  expect-throw "BAD_FORMAT": IpAddress.parse "127.0.0.1.2"
  expect-throw "BAD_FORMAT": IpAddress.parse "127.0.0.256"

test-ipv6:
  cases := [
    ["::", "0:0:0:0:0:0:0:0"],
    ["::1", "0:0:0:0:0:0:0:1"],
    ["2001:0DB8::", "2001:db8:0:0:0:0:0:0"],
    ["2001:db8::8a2e:0370:7334", "2001:db8:0:0:0:8a2e:370:7334"],
    ["1:2:3:4:5:6::7", "1:2:3:4:5:6:0:7"],
    ["102:0304:506:0708:90a:0B0c:D0e:f10", "102:304:506:708:90a:b0c:d0e:f10"],
    ["::192.0.2.128", "0:0:0:0:0:0:c000:280"],
    ["::ffff:192.0.2.128", "0:0:0:0:0:ffff:c000:280"],
    ["2001:DB8:0:1:2:3:192.0.2.128", "2001:db8:0:1:2:3:c000:280"],
    ["ffff:ffff:ffff:ffff:ffff:ffff:255.255.255.255", "ffff:ffff:ffff:ffff:ffff:ffff:ffff:ffff"],
  ]
  cases.do: | entry/List |
    literal/string := entry[0]
    address := IpAddress.parse literal
    expect address.is-ipv6
    expect-equals entry[1] address.stringify
    expect (IpAddress.is-valid literal --no-accept-ipv4 --accept-ipv6)
    expect-not (IpAddress.is-valid literal)

  expect-equals #[0x20, 1, 0x0d, 0xb8, 0, 0, 0, 0, 0, 0, 0x8a, 0x2e, 3, 0x70, 0x73, 0x34]
      (IpAddress.parse "2001:db8::8a2e:0370:7334").raw

test-malformed-ipv6:
  [
    ":", ":1", "1:", ":::1", "1:::2", "1::2::3", "1::2::",
    "1:2:3:4:5:6:7", "1:2:3:4:5:6:7:8:9", "1:2:3:4:5:6:7:8::", "::1:2:3:4:5:6:7:8",
    ":1:2:3:4:5:6:7:8", "1:2:3:4:5:6:7:8:", "1::10000", "1::g", "::0x1", " ::1", "::1 ",
    "::192.0.2", "::192.0.2.256", "::192.0.2.001", "::192.0.2.-1", "::192.0.2.1.",
    "192.0.2.1::", "::192.0.2.1:42", "1:2:3:4:5:192.0.2.1", "1:2:3:4:5:6::192.0.2.1",
    "fe80::1%eth0", "fe80::1%3", "[::1]", "[::1]:80",
  ].do: | literal/string |
    expect-not (IpAddress.is-valid literal --accept-ipv6)
    expect-throw "BAD_FORMAT": IpAddress.parse literal

test-dns-literals:
  client := dns.DnsClient ["127.0.0.1"]
  addresses := dns.dns-lookup-multi "::ffff:192.0.2.128"
      --network=NoUdp
      --client=client
      --no-accept-ipv4
      --accept-ipv6
  expect-equals [(IpAddress.parse "::ffff:c000:280")] addresses
