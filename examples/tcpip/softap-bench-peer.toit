// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the examples/LICENSE file.

import net.tcp
import net.wifi

import .softap-bench-common show *
import .wifi-test-config show *

SIDE ::= "peer"

main:
  config := WifiConfig load-wifi-config
  chunk := make-chunk
  samples := RoundSamples
  report-idle-heap --side=SIDE --phase="boot"
  network := wifi.establish --ssid=config.ssid --password=config.password --channel=CHANNEL
  try:
    if network.address.stringify != PEER-ADDRESS: throw "Unexpected SoftAP IPv4 address"
    listener := network.tcp-listen TCP-PORT
    try:
      report-idle-heap --side=SIDE --phase="listening"
      print "SOFTAP_PEER_READY channel=$CHANNEL port=$TCP-PORT"
      round := 1
      while true:
        socket := listener.accept
        // An aborted connection can wake the listener with no socket.
        if not socket: continue
        samples.reset
        error := catch:
          try:
            with-timeout --ms=ROUND-TIMEOUT-MS: serve socket chunk samples
          finally:
            socket.close
        if error:
          print "SOFTAP_PEER_ERROR round=$round $error"
          continue
        samples.report --side=SIDE --round=round
        report-idle-heap --side=SIDE --round=round --phase="closed"
        round++
    finally:
      listener.close
  finally:
    network.close

serve socket/tcp.Socket chunk/ByteArray samples/RoundSamples -> none:
  socket.no-delay = true
  start-byte := socket.in.read-byte
  samples.download.sample
  if start-byte != START-BYTE: throw "Unexpected TCP start byte"
  write-transfer socket chunk --heap=samples.download
  read-transfer socket --heap=samples.upload
  socket.out.write-byte UPLOAD-ACK --flush
  samples.upload.sample
  ECHO-COUNT.repeat:
    byte := socket.in.read-byte
    samples.echo.sample
    socket.out.write-byte byte --flush
    samples.echo.sample
