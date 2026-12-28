// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import net.tcpip.dhcp4 show *
import net.tcpip.dhcp4-server show DhcpServerConfig

import .tcpip-dhcp-test show Pair

SECOND ::= 1_000_000
HOUR ::= 3600 * SECOND

main:
  test-server-outage
  test-infinite-lease
  print "OK"

acquire lease-seconds/int -> Pair:
  pair := Pair
  pair.server.start-dhcp-server pair.now pair.server-effects
      --config=(DhcpServerConfig --lease-seconds=lease-seconds)
  pair.client.start-dhcp pair.now pair.client-effects
  pair.run --until=:: pair.client.is-ipv4-configured
  return pair

/** The address stays valid for the whole lease, even if the server is gone. */
test-server-outage:
  pair := acquire 24 * 3600
  acquired := pair.client.dhcp-lease.acquired-us
  pair.server.set-link-up false pair.now pair.server-effects
  pair.run --max-us=(30 * HOUR) --until=:: pair.client.dhcp-state == DHCP-RENEWING
  expect-equals (acquired + 12 * HOUR) pair.now
  pair.run --max-us=(30 * HOUR) --until=:: not pair.client.is-ipv4-configured
  expect-equals (acquired + 24 * HOUR) pair.now

/** RFC 2131 represents an infinite lease by 0xffffffff seconds. */
test-infinite-lease:
  pair := acquire 0xffff_ffff
  expect-equals (0xffff_ffff * SECOND) pair.client.dhcp-lease.lease-us
