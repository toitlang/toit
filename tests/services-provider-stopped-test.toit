// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

/**
Tests that clients learn that the process of their provider has stopped, even if
  they don't call it anymore.
*/

import expect show *
import monitor
import net
import system.api.network show NetworkService NetworkServiceClient
import system.base.network show ProxyingNetworkServiceProvider
import system.services

SELECTOR ::= services.ServiceSelector
    --uuid="0c8c4f43-6c34-4c0f-9f1c-6e7a4c0f1d8b"
    --major=0
    --minor=1

TAG ::= "provider-stopped-test"

main:
  test-proxies
  test-network
  test-waiting-lambdas

class Client extends services.ServiceClient:
  constructor --provider-pid/int: super SELECTOR --provider-pid=provider-pid
  open-resource --notifiable/bool -> int: return invoke_ 0 notifiable
  exit-provider -> none: invoke_ 1 null

class Proxy extends services.ServiceResourceProxy:
  stopped/monitor.Latch ::= monitor.Latch

  constructor client/Client handle/int:
    super client handle

  on-provider-stopped_ -> none:
    // Must not be called twice.
    expect-not stopped.has-value
    stopped.set true
    // Proxies may close themselves here.
    close

  wait-until-stopped -> none:
    with-timeout --ms=5_000: stopped.get
    expect is-closed

class Resource extends services.ServiceResource:
  constructor provider/services.ServiceProvider client/int --notifiable/bool:
    super provider client --notifiable=notifiable
  on-closed -> none:

class Provider extends services.ServiceProvider implements services.ServiceHandler:
  constructor:
    super "test/provider-stopped" --major=0 --minor=1
    provides SELECTOR --handler=this

  handle index/int arguments/any --gid/int --client/int -> any:
    if index == 0: return Resource this client --notifiable=arguments
    exit 0
    unreachable

open-client -> Client:
  pid := (spawn:: (Provider).install; sleep --ms=60_000).id
  client := Client --provider-pid=pid
  client.open --timeout=(Duration --s=5)
  return client

test-proxies -> none:
  client := open-client
  first := Proxy client (client.open-resource --notifiable)
  second := Proxy client (client.open-resource --notifiable)
  closed := Proxy client (client.open-resource --notifiable)
  closed.close
  late := client.open-resource --notifiable

  // Another provider, that continues to run.
  other-client := open-client
  other := Proxy other-client (other-client.open-resource --notifiable)

  expect-throw "NO_SUCH_PROCESS": client.exit-provider
  first.wait-until-stopped
  second.wait-until-stopped
  expect-not closed.stopped.has-value
  expect-not other.is-closed

  // This provider stopped before the proxy was created.
  (Proxy client late).wait-until-stopped
  client.close

  expect-throw "NO_SUCH_PROCESS": other-client.exit-provider
  other.wait-until-stopped
  other-client.close

test-network -> none:
  spawn::
    (NetworkProvider).install
    sleep --ms=500
    exit 0
  client := NetworkServiceClient (NetworkService.SELECTOR.restrict.allow --tag=TAG)
  client.open --timeout=(Duration --s=5)
  network := net.open --service=client
  closed := monitor.Latch
  network.on-closed:: closed.set true
  expect-not network.is-closed
  // No calls to the network in the meantime.
  with-timeout --ms=5_000: closed.get
  expect network.is-closed
  // Lambdas are now called immediately.
  called := false
  network.on-closed:: called = true
  expect called
  network.close
  client.close

// A process that has clients itself. The networks come from one of them.
class ClosedClientsProvider extends Provider:
  closed/monitor.Latch ::= monitor.Latch
  on-closed client/int -> none: closed.set true

/**
Lambdas that don't return must not keep other networks from being told, and
  must not stop the cleanup for the process that has stopped.
*/
test-waiting-lambdas -> none:
  provider := ClosedClientsProvider
  provider.install
  own-pid := Process.current.id
  spawn::
    client := Client --provider-pid=own-pid
    client.open --timeout=(Duration --s=5)
    (NetworkProvider).install
    sleep --ms=500
    exit 0
  client := NetworkServiceClient (NetworkService.SELECTOR.restrict.allow --tag=TAG)
  client.open --timeout=(Duration --s=5)
  told := monitor.Semaphore
  finish := monitor.Latch
  // Keeps the networks alive. A garbage collection would close them, and then their
  // lambdas aren't called.
  networks := List 3: net.open --service=client
  networks.do: | network/net.Client |
    network.on-closed::
      told.up
      finish.get
  with-timeout --ms=5_000:
    3.repeat: told.down
    provider.closed.get
  finish.set true
  networks.do: | network/net.Client |
    expect network.is-closed
    network.close
  client.close
  provider.uninstall

class NetworkProvider extends ProxyingNetworkServiceProvider:
  constructor:
    super "system/network/provider-stopped-test" --major=1 --minor=0
    provides NetworkService.SELECTOR
        --handler=this
        --priority=services.ServiceProvider.PRIORITY-UNPREFERRED
        --tags=[TAG]

  proxy-mask -> int:
    return NetworkService.PROXY-TCP | NetworkService.PROXY-UDP

  open-network -> net.Interface:
    return net.open

  close-network network/net.Interface -> none:
    network.close
