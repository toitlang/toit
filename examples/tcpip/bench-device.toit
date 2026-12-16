// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the examples/LICENSE file.

import net
import net.tcp
import net.wifi
import system

import .softap-bench-common show *
import .wifi-test-config show *

HEAP-ROUNDS ::= 3

main args/List:
  // Installed ESP32 containers use the Wi-Fi asset. Host runs take an IPv4 address.
  if not args.is-empty:
    mode := args.size == 2 ? args[1] : null
    if args.size > 2 or (mode and mode != "large" and mode != "extended"):
      throw "Expected a peer IPv4 address and an optional 'large' or 'extended' argument"
    peer := peer-address args[0]
    run-benchmark net.open peer --large=(mode == "large") --extended=(mode == "extended")
    return
  config := load-wifi-config
  credentials := WifiConfig config
  peer := peer-address (config.get "PEER_IPV4")
  network := wifi.open --ssid=credentials.ssid --password=credentials.password
  run-benchmark network peer
      --large=((config.get "LARGE_TRANSFER") == true)
      --extended=((config.get "EXTENDED") == true)

peer-address address -> net.SocketAddress:
  if address is not string or not net.IpAddress.is-valid address:
    throw "PEER_IPV4 must be an IPv4 address"
  return net.SocketAddress (net.IpAddress.parse address) TCP-PORT

run-benchmark network/net.Interface peer/net.SocketAddress -> none
    --large/bool
    --extended/bool=false:
  chunk := make-chunk --bytes=4096
  bytes := large ? LARGE-TRANSFER-BYTES : TRANSFER-BYTES
  download-rates := List ROUNDS
  upload-rates := List ROUNDS
  round-trip-times := List ROUNDS
  try:
    if large and extended: throw "LARGE_TRANSFER and EXTENDED are mutually exclusive"
    if extended and network is wifi.Client:
      ap := (network as wifi.Client).access-point
      print "BENCH_RADIO channel=$ap.channel rssi=$ap.rssi"
    print "BENCH_READY peer=$peer bytes_each_way=$bytes"
    ROUNDS.repeat: | index/int |
      round := index + 1
      with-benchmark-socket network peer --timeout-ms=(2 * ROUND-TIMEOUT-MS): | socket |
        download-rates[index] = rate bytes (download socket --bytes=bytes)
        upload-rates[index] = rate bytes (upload socket chunk --bytes=bytes)
        round-trip-times[index] = measure-rtt socket
      stats := system.process-stats
      print "BENCH_ROUND round=$round download_kbit_s=$download-rates[index] upload_kbit_s=$upload-rates[index] mean_rtt_us=$round-trip-times[index] free_bytes=$stats[system.STATS-INDEX-SYSTEM-FREE-MEMORY] largest_free_bytes=$stats[system.STATS-INDEX-SYSTEM-LARGEST-FREE]"
    if extended: run-extended-benchmark network peer chunk
  finally:
    network.close
  print "BENCH_SUMMARY rounds=$ROUNDS download_median_kbit_s=$(median download-rates) upload_median_kbit_s=$(median upload-rates) median_mean_rtt_us=$(median round-trip-times)"
  print "BENCH_DONE"

run-extended-benchmark network/net.Interface peer/net.SocketAddress chunk/ByteArray -> none:
  bytes := LARGE-TRANSFER-BYTES
  print "BENCH_LARGE_START"
  with-benchmark-socket network peer --timeout-ms=(2 * ROUND-TIMEOUT-MS): | socket |
    down := rate bytes (download socket --bytes=bytes)
    print "BENCH_LARGE_DOWN kbit_s=$down"
    up := rate bytes (upload socket chunk --bytes=bytes)
    print "BENCH_LARGE_UP kbit_s=$up"
    rtt := measure-rtt socket
    print "BENCH_LARGE_RTT mean_rtt_us=$rtt"

  download-heap := HeapSamples
  upload-heap := HeapSamples
  report-idle-heap --side="station" --phase="connected"
  HEAP-ROUNDS.repeat:
    with-benchmark-socket network peer --timeout-ms=ROUND-TIMEOUT-MS: | socket |
      start-download socket --bytes=TRANSFER-BYTES
      read-transfer socket --heap=download-heap
      write-transfer socket chunk --heap=upload-heap
      verify-upload-ack socket
      measure-rtt socket
  download-heap.report --side="station" --round=HEAP-ROUNDS --phase="download"
  upload-heap.report --side="station" --round=HEAP-ROUNDS --phase="upload"
  report-idle-heap --side="station" --phase="closed"

with-benchmark-socket network/net.Interface peer/net.SocketAddress --timeout-ms/int [block] -> none:
  with-timeout --ms=timeout-ms:
    socket := network.tcp-connect peer
    try:
      socket.no-delay = true
      block.call socket
    finally:
      socket.close

download socket/tcp.Socket --bytes/int -> int:
  start := Time.monotonic-us
  start-download socket --bytes=bytes
  read-transfer socket --bytes=bytes
  return Time.monotonic-us - start

start-download socket/tcp.Socket --bytes/int -> none:
  socket.out.write-byte (bytes == LARGE-TRANSFER-BYTES ? LARGE-START-BYTE : START-BYTE) --flush

upload socket/tcp.Socket chunk/ByteArray --bytes/int -> int:
  start := Time.monotonic-us
  write-transfer socket chunk --bytes=bytes
  verify-upload-ack socket
  return Time.monotonic-us - start

verify-upload-ack socket/tcp.Socket -> none:
  if socket.in.read-byte != UPLOAD-ACK: throw "Unexpected TCP upload acknowledgment"

measure-rtt socket/tcp.Socket -> int:
  start := Time.monotonic-us
  ECHO-COUNT.repeat: | index/int |
    socket.out.write-byte index --flush
    if socket.in.read-byte != index: throw "TCP echo mismatch"
  return (Time.monotonic-us - start) / ECHO-COUNT

rate bytes/int elapsed-us/int -> int:
  return bytes * 8000 / (max 1 elapsed-us)

median values/List -> int:
  values.sort --in-place
  return values[values.size / 2]
