// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the examples/LICENSE file.

import net.tcp
import net.wifi
import system

import .softap-bench-common show *
import .wifi-test-config show *

SIDE ::= "pressure-station"
PRESSURE-KIB ::= [0, 24, 40, 48, 0]
PRESSURE-BLOCK-BYTES ::= 1024
SETTLE-MS ::= 300

main:
  config := WifiConfig load-wifi-config
  chunk := make-chunk
  heap := HeapSamples
  report-idle-heap --side=SIDE --phase="boot"
  network := wifi.open --ssid=config.ssid --password=config.password
  try:
    sleep --ms=1500
    report-idle-heap --side=SIDE --phase="associated"
    with-timeout --ms=ROUND-TIMEOUT-MS:
      socket := network.tcp-connect PEER-ADDRESS TCP-PORT
      try:
        run-transfer socket chunk heap
      finally:
        socket.close
  finally:
    network.close
  print "SOFTAP_PRESSURE_DONE download_bytes=$TRANSFER-BYTES upload_bytes=$TRANSFER-BYTES echoes=$ECHO-COUNT"

run-transfer socket/tcp.Socket chunk/ByteArray heap/HeapSamples -> none:
  socket.no-delay = true
  start := Time.monotonic-us
  socket.out.write-byte START-BYTE --flush
  heap.sample
  read-transfer socket --heap=heap
  elapsed := Time.monotonic-us - start
  print "SOFTAP_PRESSURE_DOWNLOAD bytes=$TRANSFER-BYTES elapsed_us=$elapsed kbit_s=$(rate TRANSFER-BYTES elapsed)"
  heap.report --side=SIDE --phase="download" --round=1

  upload-with-pressure socket chunk heap
  if socket.in.read-byte != UPLOAD-ACK: throw "Unexpected TCP upload acknowledgment"
  ECHO-COUNT.repeat: | index/int |
    socket.out.write-byte index --flush
    if socket.in.read-byte != index: throw "TCP echo mismatch"

upload-with-pressure socket/tcp.Socket chunk/ByteArray heap/HeapSamples -> none:
  held := []
  total-chunks := TRANSFER-BYTES / CHUNK-BYTES
  sent-chunks := 0
  PRESSURE-KIB.size.repeat: | stage/int |
    target := PRESSURE-KIB[stage] * 1024
    if target % PRESSURE-BLOCK-BYTES != 0: throw "Pressure must use whole blocks"
    blocks := target / PRESSURE-BLOCK-BYTES
    if blocks < held.size:
      while held.size > blocks: held.remove-last
      system.process-stats --gc
    (blocks - held.size).repeat:
      held.add (ByteArray.external PRESSURE-BLOCK-BYTES)
    sleep --ms=SETTLE-MS

    end-chunks := (stage + 1) * total-chunks / PRESSURE-KIB.size
    stage-chunks := end-chunks - sent-chunks
    heap.reset
    heap.sample
    start := Time.monotonic-us
    stage-chunks.repeat:
      socket.out.write chunk
      heap.sample
      if chunk.size != CHUNK-BYTES: throw "TCP write consumed the send buffer"
    socket.out.flush
    elapsed := Time.monotonic-us - start
    sent-chunks = end-chunks

    bytes := stage-chunks * CHUNK-BYTES
    print "SOFTAP_PRESSURE_UPLOAD stage=$stage held_bytes=$(held.size * PRESSURE-BLOCK-BYTES) bytes=$bytes elapsed_us=$elapsed kbit_s=$(rate bytes elapsed)"
    heap.report --side=SIDE --phase="upload-$stage" --round=1

rate bytes/int elapsed-us/int -> int:
  return bytes * 8000 / (max 1 elapsed-us)
