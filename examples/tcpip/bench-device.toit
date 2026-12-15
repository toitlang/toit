// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the examples/LICENSE file.

// Device side of the TCP throughput benchmark. Prints download and upload
// rates and the round-trip time against bench-peer.toit.
import net
import system

SIZE ::= 262144
PEER ::= "192.168.77.248"

main:
  network := net.open
  socket := network.tcp-connect PEER 7799
  socket.no-delay = true
  // Download.
  start := Time.monotonic-us
  got := 0
  while got < SIZE:
    data := socket.in.read
    if not data: throw "EOF"
    got += data.size
  download-us := Time.monotonic-us - start
  // Upload.
  chunk := ByteArray 4096: it & 0xff
  start = Time.monotonic-us
  sent := 0
  while sent < SIZE:
    n := min chunk.size (SIZE - sent)
    socket.out.write chunk[..n]
    sent += n
  upload-us := Time.monotonic-us - start
  // RTT.
  start = Time.monotonic-us
  50.repeat:
    socket.out.write #['x']
    r := socket.in.read
    if not r: throw "EOF"
  rtt-us := (Time.monotonic-us - start) / 50
  socket.close
  stats := system.process-stats
  print "BENCH download=$(SIZE * 8000 / download-us) kbit/s ($download-us us) upload=$(SIZE * 8000 / upload-us) kbit/s ($upload-us us) rtt=$rtt-us us free=$(stats[7]) largest=$(stats[8])"
  print "BENCH_DONE"
