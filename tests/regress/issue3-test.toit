// Copyright (C) 2018 Toitware ApS.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import net
import net.modules.tcp

// https://github.com/toitware/toit/issues/3

expect name [code]:
  expect-equals
    name
    catch code

main:
  // Port 47 is reserved/unassigned.
  network := net.open
  socket := tcp.TcpSocket network
  expect "Connection refused": socket.connect "localhost" 47
