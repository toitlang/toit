// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the examples/LICENSE file.

// Host side of the TCP throughput benchmark; run with `toit run`, then run
// bench-device.toit on the device with the host address.
import net
import net.tcp

SIZE ::= 262144

main:
  network := net.open
  server := network.tcp-listen 7799
  print "BENCH_PEER_LISTENING"
  while true:
    socket := server.accept
    if not socket: continue
    task::
      e := catch: serve socket
      if e: print "BENCH_PEER_ERROR $e"
      socket.close

serve socket/tcp.Socket:
  socket.no-delay = true
  chunk := ByteArray 4096: it & 0xff
  // Download: send SIZE bytes.
  sent := 0
  while sent < SIZE:
    n := min chunk.size (SIZE - sent)
    socket.out.write chunk[..n]
    sent += n
  // Upload: receive SIZE bytes.
  got := 0
  while got < SIZE:
    data := socket.in.read
    if not data: break
    got += data.size
  // RTT: echo 50 single bytes.
  for i := 0; i < 50; i++:
    data := socket.in.read
    if not data: break
    socket.out.write data
  print "BENCH_PEER_DONE got=$got"
