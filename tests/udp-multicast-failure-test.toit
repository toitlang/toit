// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import net
import system.api.network show NetworkService NetworkServiceClient
import system.base.network show ProxyingNetworkServiceProvider
import system.services show ServiceProvider

/**
Tests that a multicast socket is closed if it can't join the group.
*/

TAG ::= "multicast-failure-test-$(random 1024)"
NOT-MULTICAST ::= net.IpAddress #[10, 1, 2, 3]

main:
  network := net.open
  test network
  network.close

  service := ProxyService
  service.install
  client := (NetworkServiceClient (NetworkService.SELECTOR.restrict.allow --tag=TAG)).open
      as NetworkServiceClient
  network = net.open --service=client
  test network
  network.close
  service.uninstall

test network/net.Client:
  // Find a port that is probably free.
  socket := network.udp-open
  port := socket.local-address.port
  socket.close

  // The system needs a moment until the port of a closed socket can be used again. Don't
  // poll: the garbage collector would release a forgotten socket.
  sleep --ms=100
  exception := catch:
    network.udp-open-multicast NOT-MULTICAST port --reuse-address=false
  expect-not-null exception
  expect-not-equals "Address already in use" exception

  // If the socket were still open, then its port would be in use.
  sleep --ms=100
  socket = network.udp-open --port=port
  socket.close

class ProxyService extends ProxyingNetworkServiceProvider:
  constructor:
    super "system/network/multicast-failure-test" --major=1 --minor=0
    provides NetworkService.SELECTOR
        --handler=this
        --priority=ServiceProvider.PRIORITY-UNPREFERRED
        --tags=[TAG]

  proxy-mask -> int: return NetworkService.PROXY-UDP
  open-network -> net.Interface: return net.open
  close-network network/net.Interface -> none: network.close
