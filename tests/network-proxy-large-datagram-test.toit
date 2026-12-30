// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import net
import net.udp
import system.api.network show NetworkService NetworkServiceClient
import system.base.network show ProxyingNetworkServiceProvider
import system.services show ServiceProvider

/**
Tests that UDP sockets that go through a network service never split a datagram.
*/

TAG ::= "large-datagram-test-$(random 1024)"
LOCALHOST ::= net.IpAddress.parse "127.0.0.1"

main:
  service := ProxyService
  service.install
  client := (NetworkServiceClient (NetworkService.SELECTOR.restrict.allow --tag=TAG)).open
      as NetworkServiceClient
  network := net.open --service=client
  receiver := net.open.udp-open
  address := net.SocketAddress LOCALHOST receiver.local-address.port
  socket := network.udp-open
  socket.connect address

  [1, 1472, 2047, 2048].do: | size/int |
    data := create-data size
    expect-equals size (socket.write data)
    expect-equals data (receive receiver)

  // The limit is for the part that is sent.
  data := create-data 5000
  expect-equals 2048 (socket.write data 1000 3048)
  expect-equals data[1000..3048] (receive receiver)

  [2049, 4096, 5000].do: | size/int |
    expect-throw "DATAGRAM_TOO_LARGE": socket.write (create-data size)
  expect-throw "DATAGRAM_TOO_LARGE": socket.write data 1000 3049
  expect-throw "DATAGRAM_TOO_LARGE": socket.write ("x" * 2049)

  // Sending datagrams with an address doesn't have this limit.
  unconnected := network.udp-open
  unconnected.send (udp.Datagram data address)
  unconnected.close
  expect-equals data (receive receiver)

  // Nothing was sent by the calls that threw, and the socket still works.
  socket.write "done"
  expect-equals "done" (receive receiver).to-string

  socket.close
  receiver.close
  network.close
  service.uninstall

create-data size/int -> ByteArray:
  return ByteArray size: it & 0xff

receive socket/udp.Socket -> ByteArray:
  return with-timeout --ms=10_000: socket.receive.data

class ProxyService extends ProxyingNetworkServiceProvider:
  constructor:
    super "system/network/large-datagram-test" --major=1 --minor=0
    provides NetworkService.SELECTOR
        --handler=this
        --priority=ServiceProvider.PRIORITY-UNPREFERRED
        --tags=[TAG]

  proxy-mask -> int:
    return NetworkService.PROXY-UDP

  open-network -> net.Interface:
    return net.open

  close-network network/net.Interface -> none:
    network.close
