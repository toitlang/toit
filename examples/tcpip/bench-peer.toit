// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the examples/LICENSE file.

import net
import net.tcp

import .softap-bench-common show *

main:
  network := net.open
  chunk := make-chunk --bytes=4096
  try:
    server := network.tcp-listen TCP-PORT
    try:
      print "BENCH_PEER_LISTENING"
      while true:
        socket := server.accept
        if not socket: continue
        error := catch:
          try:
            with-timeout --ms=(2 * ROUND-TIMEOUT-MS): serve socket chunk
          finally:
            socket.close
        if error: print "BENCH_PEER_ERROR $error"
    finally:
      server.close
  finally:
    network.close

serve socket/tcp.Socket chunk/ByteArray -> none:
  socket.no-delay = true
  start-byte := socket.in.read-byte
  if start-byte != START-BYTE and start-byte != LARGE-START-BYTE:
    throw "Unexpected TCP start byte"
  bytes := start-byte == LARGE-START-BYTE ? LARGE-TRANSFER-BYTES : TRANSFER-BYTES
  write-transfer socket chunk --bytes=bytes
  read-transfer socket --bytes=bytes
  socket.out.write-byte UPLOAD-ACK --flush
  ECHO-COUNT.repeat: | index/int |
    if socket.in.read-byte != index: throw "Unexpected TCP echo request"
    socket.out.write-byte index --flush
  print "BENCH_PEER_DONE got=$bytes"
