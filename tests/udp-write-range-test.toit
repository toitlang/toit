// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import net
import net.modules.udp

import .io-utils

/** Tests writing a part of data that is neither a string nor a byte array. */
main:
  network := net.open
  receiver := udp.Socket network "127.0.0.1" 0
  sender := udp.Socket network "127.0.0.1" 0
  sender.connect
      net.SocketAddress
          net.IpAddress.parse "127.0.0.1"
          receiver.local-address.port

  data := FakeData "0123456789"
  expect-equals 3 (sender.write data 2 5)
  expect-equals "234" receiver.receive.data.to-string
  expect-equals 3 (sender.write "0123456789" 2 5)
  expect-equals "234" receiver.receive.data.to-string

  sender.close
  receiver.close
  network.close
