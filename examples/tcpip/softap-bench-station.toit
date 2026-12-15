// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the examples/LICENSE file.

import net
import net.tcp
import net.wifi

import .softap-bench-common show *
import .wifi-test-config show *

SIDE ::= "station"

class RoundTimes:
  download-us/int
  upload-us/int
  rtt-us/int

  constructor --.download-us --.upload-us --.rtt-us:

  report round/int -> none:
    print "SOFTAP_ROUND round=$round download_kbit_s=$(rate download-us) upload_kbit_s=$(rate upload-us) mean_rtt_us=$rtt-us"

main:
  config := WifiConfig load-wifi-config
  chunk := make-chunk
  samples := RoundSamples
  results := List ROUNDS
  report-idle-heap --side=SIDE --phase="boot"
  network := wifi.open --ssid=config.ssid --password=config.password
  try:
    sleep --ms=1500
    report-idle-heap --side=SIDE --phase="associated"
    ROUNDS.repeat: | index/int |
      round := index + 1
      samples.reset
      times/RoundTimes? := null
      with-timeout --ms=ROUND-TIMEOUT-MS:
        socket := network.tcp-connect PEER-ADDRESS TCP-PORT
        try:
          times = run-round socket chunk samples
        finally:
          socket.close
      results[index] = times
      times.report round
      samples.report --side=SIDE --round=round
      sleep --ms=1000
      report-idle-heap --side=SIDE --round=round --phase="closed"
  finally:
    network.close
  sleep --ms=1000
  report-idle-heap --side=SIDE --phase="wifi-off"
  download-us := median (results.map: | times/RoundTimes | times.download-us)
  upload-us := median (results.map: | times/RoundTimes | times.upload-us)
  rtt-us := median (results.map: | times/RoundTimes | times.rtt-us)
  print "SOFTAP_DONE rounds=$ROUNDS download_median_kbit_s=$(rate download-us) upload_median_kbit_s=$(rate upload-us) median_mean_rtt_us=$rtt-us"

run-round socket/tcp.Socket chunk/ByteArray samples/RoundSamples -> RoundTimes:
  socket.no-delay = true
  start := Time.monotonic-us
  socket.out.write-byte START-BYTE --flush
  samples.download.sample
  read-transfer socket --heap=samples.download
  download-us := Time.monotonic-us - start

  start = Time.monotonic-us
  write-transfer socket chunk --heap=samples.upload
  ack := socket.in.read-byte
  samples.upload.sample
  if ack != UPLOAD-ACK: throw "Unexpected TCP upload acknowledgment"
  upload-us := Time.monotonic-us - start

  start = Time.monotonic-us
  ECHO-COUNT.repeat: | index/int |
    socket.out.write-byte index --flush
    samples.echo.sample
    echoed := socket.in.read-byte
    samples.echo.sample
    if echoed != index: throw "TCP echo mismatch"
  rtt-us := (Time.monotonic-us - start) / ECHO-COUNT
  return RoundTimes --download-us=download-us --upload-us=upload-us --rtt-us=rtt-us

rate elapsed-us/int -> int:
  return TRANSFER-BYTES * 8000 / elapsed-us

median values/List -> int:
  values.sort --in-place
  return values[values.size / 2]
