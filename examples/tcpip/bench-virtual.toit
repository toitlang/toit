// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the examples/LICENSE file.

// Runs both TCP endpoints in one VM to measure the stack without Wi-Fi or RPC.
import net
import net.tcpip show InterfaceConfig StackNetwork VirtualLink
import monitor show Latch

import .bench-device show run-benchmark
import .bench-peer show serve
import .softap-bench-common show TCP-PORT ROUNDS make-chunk

main:
  station := VirtualLink
  peer := VirtualLink
  station.connect peer
  address := net.IpAddress #[10, 0, 0, 2]
  server := StackNetwork "peer" peer (InterfaceConfig #[2, 0, 0, 0, 0, 2] address.raw)
  try:
    listener := server.tcp-listen TCP-PORT
    done := Latch
    task::
      chunk := make-chunk --bytes=4096
      ROUNDS.repeat:
        socket := listener.accept
        try:
          serve socket chunk
        finally:
          socket.close
      done.set true
    client := StackNetwork "station" station (InterfaceConfig #[2, 0, 0, 0, 0, 1] #[10, 0, 0, 1])
    run-benchmark client (net.SocketAddress address TCP-PORT) --large
    done.get
    listener.close
  finally:
    server.close
