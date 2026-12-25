// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

/**
A connectivity listener that has no memory for a notification gets the next ones, and
  doesn't affect the network or the other listeners.
*/

import expect show *
import monitor
import net
import net.connectivity show ConnectivityListener_
import net.tcpip show *

HEAP ::= 200_000
ADDRESS ::= #[10, 0, 0, 1]

ballast/Cell? := null

class Cell:
  next/any
  data/any
  constructor .next .data=null:

fill-memory -> none:
  [10_000, 1_000, 100].do: | size/int |
    catch: while true: ballast = Cell ballast (ByteArray size)
  catch: while true: ballast = Cell ballast

class FailingListener extends ConnectivityListener_:
  failures/int := 0

  constructor callback/Lambda:
    super callback

  update up/bool address/ByteArray? -> none:
    if failures > 0:
      failures--
      throw "OUT_OF_MEMORY"
    super up address

main:
  with-timeout --ms=10_000: test-network
  test-listener

test-listener:
  set-max-heap-size_ HEAP
  states := []
  listener := ConnectivityListener_:: | state/net.Connectivity | states.add state.link-up
  listener.update true ADDRESS
  sleep --ms=10
  expect-equals [true] states

  fill-memory
  error := catch: listener.update false ADDRESS
  ballast = null
  // There wasn't enough memory for the task.
  expect-not-null error
  listener.update false ADDRESS
  sleep --ms=10
  expect-equals [true, false] states

test-network:
  link := VirtualLink
  link.connect VirtualLink
  network := StackNetwork "a" link (InterfaceConfig #[2, 0, 0, 0, 0, 1] ADDRESS)
  try:
    expect (network.wait-for-link)
    failing-events := monitor.Channel 4
    events := monitor.Channel 4
    failing := FailingListener:: | state/net.Connectivity | failing-events.send state.address
    network.add-connectivity-listener_ failing
    network.add-connectivity-listener_
        ConnectivityListener_:: | state/net.Connectivity | events.send state.address
    expect-equals (net.IpAddress ADDRESS) failing-events.receive
    expect-equals (net.IpAddress ADDRESS) events.receive

    failing.failures = 1
    network.clear-ipv4-configuration
    expect-null events.receive
    // The next use of the network delivers the missed notification.
    network.ipv4-configuration
    expect-null failing-events.receive
    expect-not network.is-closed
  finally:
    network.close
