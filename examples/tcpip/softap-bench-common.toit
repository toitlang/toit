// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the examples/LICENSE file.

import crypto.adler32 show Adler32
import io show BIG-ENDIAN
import net.tcp
import system

PEER-ADDRESS ::= "200.200.200.1"
TCP-PORT ::= 7799
CHANNEL ::= 6
TRANSFER-BYTES ::= 256 * 1024
LARGE-TRANSFER-BYTES ::= 4 * 1024 * 1024
CHUNK-BYTES ::= 1024
TRANSFER-ADLER32_ ::= 0x8f90_1de3
LARGE-TRANSFER-ADLER32_ ::= 0x9eff_de30
ECHO-COUNT ::= 50
ROUNDS ::= 5
ROUND-TIMEOUT-MS ::= 60_000
START-BYTE ::= 's'
LARGE-START-BYTE ::= 'L'
UPLOAD-ACK ::= 'a'

// All measurements on each device run in one task.
stats_/List ::= List (system.STATS-INDEX-FULL-COMPACTING-GC-COUNT + 1)

class HeapSamples:
  min-free_/int := int.MAX
  min-largest_/int := int.MAX
  count_/int := 0

  reset -> none:
    min-free_ = int.MAX
    min-largest_ = int.MAX
    count_ = 0

  sample -> none:
    system.process-stats stats_
    min-free_ = min min-free_ stats_[system.STATS-INDEX-SYSTEM-FREE-MEMORY]
    min-largest_ = min min-largest_ stats_[system.STATS-INDEX-SYSTEM-LARGEST-FREE]
    count_++

  report --side/string --phase/string --round/int -> none:
    print "SOFTAP_HEAP side=$side round=$round phase=$phase min_free_bytes=$min-free_ min_largest_free_bytes=$min-largest_ samples=$count_"

class RoundSamples:
  download/HeapSamples := HeapSamples
  upload/HeapSamples := HeapSamples
  echo/HeapSamples := HeapSamples

  reset -> none:
    download.reset
    upload.reset
    echo.reset

  report --side/string --round/int -> none:
    download.report --side=side --round=round --phase="download"
    upload.report --side=side --round=round --phase="upload"
    echo.report --side=side --round=round --phase="echo"

report-idle-heap --side/string --phase/string --round/int=0 -> none:
  system.process-stats --gc stats_
  print "SOFTAP_IDLE side=$side round=$round phase=$phase free_bytes=$stats_[system.STATS-INDEX-SYSTEM-FREE-MEMORY] largest_free_bytes=$stats_[system.STATS-INDEX-SYSTEM-LARGEST-FREE]"

make-chunk --bytes/int=CHUNK-BYTES -> ByteArray:
  chunk := ByteArray.external bytes
  chunk.fill: it & 0xff
  return chunk

write-transfer socket/tcp.Socket chunk/ByteArray -> none
    --bytes/int=TRANSFER-BYTES
    --heap/HeapSamples?=null:
  chunk-size := chunk.size
  if bytes % chunk-size != 0: throw "TCP transfer needs whole chunks"
  (bytes / chunk-size).repeat:
    socket.out.write chunk
    if heap: heap.sample
    if chunk.size != chunk-size: throw "TCP write consumed the send buffer"
  socket.out.flush

read-transfer socket/tcp.Socket -> none
    --bytes/int=TRANSFER-BYTES
    --heap/HeapSamples?=null:
  if bytes != TRANSFER-BYTES and bytes != LARGE-TRANSFER-BYTES:
    throw "Unsupported TCP transfer size"
  expected := bytes == TRANSFER-BYTES ? TRANSFER-ADLER32_ : LARGE-TRANSFER-ADLER32_
  checksum := Adler32
  remaining := bytes
  while remaining > 0:
    data := socket.in.read --max-size=remaining
    if heap: heap.sample
    if not data or data.is-empty: throw "Incomplete TCP transfer ($remaining bytes left)"
    checksum.add data
    remaining -= data.size
  if (BIG-ENDIAN.uint32 checksum.get 0) != expected:
    throw "TCP transfer checksum mismatch"
