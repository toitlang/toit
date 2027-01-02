// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import monitor
import net

import system.api.network show NetworkService NetworkServiceClient
import system.base.network show ProxyingNetworkServiceProvider
import system.services show ServiceProvider

/**
Tests proxied networks that are lost, and that need some time until they are closed.

For example, a modem must be powered off before the network can be opened again.
*/

TAG ::= "lost-network-$(random 1024)"

class Provider extends ProxyingNetworkServiceProvider:
  open-count/int := 0
  close-ms/int := 200
  // Whether the network is lost before anybody learns about it.
  lose-immediately/bool := false
  is-on/bool := false
  current/net.Interface? := null
  // Whether the subclass calls $disconnect while the network is being opened or closed.
  disconnect-in-between/bool := false
  // A modem driver needs its session for closing the network.
  session/monitor.Mutex ::= monitor.Mutex
  on-closing/Lambda? := null
  // Whether telling the clients fails, for example because there isn't enough memory.
  fail-to-find-clients/bool := false

  constructor:
    super "system/network/lost-test" --major=0 --minor=1
    provides NetworkService.SELECTOR
        --handler=this
        --priority=ServiceProvider.PRIORITY-UNPREFERRED
        --tags=[TAG]

  proxy-mask -> int:
    return NetworkService.PROXY-ADDRESS | NetworkService.PROXY-RESOLVE | NetworkService.PROXY-UDP | NetworkService.PROXY-TCP

  open-network -> net.Interface:
    // There is only one modem.
    expect-not is-on
    is-on = true
    open-count++
    current = net.open --name="modem-$open-count"
    if lose-immediately: current.close
    if disconnect-in-between: disconnect
    return current

  close-network network/net.Interface -> none:
    expect-identical current network
    if disconnect-in-between: disconnect
    if on-closing: on-closing.call
    session.do: network.close
    sleep --ms=close-ms
    current = null
    is-on = false

  resources-do [block] -> none:
    if fail-to-find-clients: throw "MALLOC_FAILED"
    super block

  lose -> none:
    current.close

open -> net.Client:
  service := (NetworkServiceClient (NetworkService.SELECTOR.restrict.allow --tag=TAG)).open
  return net.open --service=(service as NetworkServiceClient)

main:
  provider := Provider
  provider.install
  test-reconnect-while-closing provider
  test-close-while-closing provider
  test-calls-while-closing provider
  test-lost-while-connecting provider
  test-disconnect provider
  test-disconnect-while-changing provider
  test-disconnect-with-session provider
  test-failure-while-closing provider
  provider.uninstall

expect-off provider/Provider -> none:
  // Turning the network off is done when the last client has closed it.
  expect-not provider.is-on
  expect-equals 0 provider.state_.usage_
  expect-null provider.state_.module

/** A new client waits until the lost network is closed, and gets a new one. */
test-reconnect-while-closing provider/Provider:
  old := open
  lost := monitor.Latch
  old.on-closed:: lost.set true
  task:: provider.lose
  sleep --ms=50
  network := open
  expect-equals "modem-$provider.open-count" network.name
  expect (lost.has-value or not old.is-closed)
  with-timeout --ms=2_000: lost.get
  expect old.is-closed
  // The new network has nothing to do with the old one.
  sleep --ms=300
  expect-not network.is-closed
  network.udp-open.close
  network.close
  expect-off provider

/** The user of a lost network often closes it at once, and opens another one. */
test-close-while-closing provider/Provider:
  old := open
  task:: provider.lose
  sleep --ms=50
  old.close
  network := open
  sleep --ms=300
  expect-not network.is-closed
  network.udp-open.close
  network.close
  expect-off provider

test-calls-while-closing provider/Provider:
  // Long enough for all the calls, even on a slow machine.
  provider.close-ms = 1_000
  network := open
  task:: provider.lose
  sleep --ms=50
  // The client doesn't know yet that the network is gone.
  expect-not network.is-closed
  expect-throw "NETWORK_CLOSED": network.address
  expect-throw "NETWORK_CLOSED": network.resolve "localhost"
  expect-throw "NETWORK_CLOSED": network.udp-open
  expect-throw "NETWORK_CLOSED": network.udp-open-multicast
  expect-throw "NETWORK_CLOSED": network.tcp-listen 0
  expect-throw "NETWORK_CLOSED": network.tcp-connect (net.SocketAddress (net.IpAddress #[127, 0, 0, 1]) 1)
  network.close
  provider.close-ms = 200
  expect-off provider

test-lost-while-connecting provider/Provider:
  provider.lose-immediately = true
  expect-throw "NETWORK_CLOSED": open
  provider.lose-immediately = false
  expect-off provider
  open.close
  expect-off provider

test-disconnect provider/Provider:
  networks := List 3: open
  provider.disconnect
  yield
  networks.do: expect it.is-closed
  expect-off provider
  // Does nothing without a network.
  provider.disconnect

/** Subclasses can call 'disconnect' in the methods that open and close the network. */
test-disconnect-while-changing provider/Provider:
  provider.disconnect-in-between = true
  with-timeout --ms=5_000:
    network := open
    expect-not network.is-closed
    network.close
  provider.disconnect-in-between = false
  expect-off provider

/**
A driver can call 'disconnect' after an error while it uses the session of the modem.
Another task that is closing the network needs the session, too.
*/
test-disconnect-with-session provider/Provider:
  network := open
  has-session := monitor.Latch
  is-closing := monitor.Latch
  done := monitor.Latch
  provider.on-closing = :: is-closing.set true
  task::
    provider.session.do:
      has-session.set true
      is-closing.get
      provider.disconnect
    done.set true
  has-session.get
  with-timeout --ms=5_000:
    network.close
    done.get
  provider.on-closing = null
  expect-off provider

/** The next client must get a new network, even if the old clients can't be told. */
test-failure-while-closing provider/Provider:
  old := open
  provider.fail-to-find-clients = true
  expect-throw "MALLOC_FAILED": provider.lose
  provider.fail-to-find-clients = false
  network := open
  expect-equals "modem-$provider.open-count" network.name
  network.udp-open.close
  network.close
  old.close
  expect-off provider
