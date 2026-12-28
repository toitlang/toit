// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *

import .tcpip-ipv6-discovery-test show *

main:
  test-short-outage
  test-second-router
  print "OK"

/** The route survives a router that doesn't answer for a while. */
test-short-outage:
  host := Host --address=STATIC-ADDRESS
  host.advance-to SECOND
  host.receive (router-header 1800)
  host.transmissions
  host.send OFF-LINK-PEER #[1]
  host.advance-to 10 * SECOND
  host.effects.drain: null  // The failed solicitations.

  expect (host.send OFF-LINK-PEER #[2]).is-queued
  expect-solicitation host.next-transmission HOST-LINK PEER-LINK
  answer := neighbor-message NEIGHBOR-ADVERTISEMENT PEER-LINK --mac=PEER-MAC --flags=0xe0
  host.receive answer --destination=HOST-LINK
  expect-datagram host.next-transmission STATIC-ADDRESS OFF-LINK-PEER #[2]
  // The lifetime of the advertisement still counts.
  host.advance-to 1900 * SECOND
  host.effects.drain: null
  expect-equals "no-route" (host.send OFF-LINK-PEER).reason

/** Another router takes over from one that doesn't answer. */
test-second-router:
  host := Host --address=STATIC-ADDRESS
  host.advance-to SECOND
  host.receive (router-header 1800)
  host.receive (router-header 1800) --source=SECOND-PEER-LINK
  host.transmissions
  host.send OFF-LINK-PEER #[1]
  expect-solicitation host.next-transmission HOST-LINK PEER-LINK
  host.advance-to 10 * SECOND
  host.effects.drain: null
  host.send OFF-LINK-PEER #[2]
  expect-solicitation host.next-transmission HOST-LINK SECOND-PEER-LINK
