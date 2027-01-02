// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import net
import net.udp
import system.services show *

/**
Checks that empty byte arrays can be sent to other processes.

Primitives can return empty arrays that are allocated outside of the heap, for
  example for an empty datagram. The receiver used to get an array that looked as
  if its content had been given away.
*/
main:
  provider := EmptyServiceProvider
  provider.install
  client := (EmptyServiceClient).open as EmptyServiceClient

  check client.receive
  // The same array twice in one message.
  arrays := client.receive-twice
  check arrays[0]
  check arrays[1]

  client.close
  provider.uninstall

check bytes/ByteArray:
  expect-equals 0 bytes.size
  expect bytes == #[]
  expect #[] == bytes
  expect-equals "#[]" bytes.stringify
  expect-equals #[1] bytes + #[1]
  expect-equals #[] bytes.copy

interface EmptyService:
  static SELECTOR ::= ServiceSelector
      --uuid="aa9e5fd1-a5e9-464e-b2ef-92bf15ea02cb"
      --major=1
      --minor=0

  receive -> ByteArray
  static RECEIVE-INDEX ::= 0

  receive-twice -> List
  static RECEIVE-TWICE-INDEX ::= 1

class EmptyServiceClient extends ServiceClient implements EmptyService:
  static SELECTOR ::= EmptyService.SELECTOR
  constructor selector/ServiceSelector=SELECTOR:
    assert: selector.matches SELECTOR
    super selector

  receive -> ByteArray:
    return invoke_ EmptyService.RECEIVE-INDEX null

  receive-twice -> List:
    return invoke_ EmptyService.RECEIVE-TWICE-INDEX null

class EmptyServiceProvider extends ServiceProvider implements EmptyService ServiceHandler:
  constructor:
    super "test/empty" --major=1 --minor=0
    provides EmptyService.SELECTOR --handler=this

  handle index/int arguments/any --gid/int --client/int -> any:
    if index == EmptyService.RECEIVE-INDEX: return receive
    if index == EmptyService.RECEIVE-TWICE-INDEX: return receive-twice
    unreachable

  receive -> ByteArray:
    network := net.open
    socket := network.udp-open
    try:
      address := net.SocketAddress (net.IpAddress.parse "127.0.0.1") socket.local-address.port
      socket.send (udp.Datagram #[] address)
      return (with-timeout --ms=10_000: socket.receive).data
    finally:
      socket.close
      network.close

  receive-twice -> List:
    bytes := receive
    return [bytes, bytes]
