// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

// Several processes create server sockets at the same time. Every one of them
// must get the address that it asked for.

import expect show *
import net
import net.modules.tcp

PROCESSES ::= 6
ROUNDS ::= 500

main:
  PROCESSES.repeat:
    spawn:: listen-repeatedly

listen-repeatedly -> none:
  network := net.open
  ROUNDS.repeat:
    socket := tcp.TcpServerSocket network
    socket.listen "127.0.0.1" 0
    expect-equals "127.0.0.1" socket.local-address.ip.stringify
    socket.close
  network.close
