// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the examples/LICENSE file.

import net
import net.tcp
import net.wifi
import system

import .softap-bench-common show *
import .wifi-test-config show *

main args/List:
  // Installed ESP32 containers use the Wi-Fi asset. Host runs take an IPv4 address.
  if not args.is-empty:
    if args.size > 2 or (args.size == 2 and args[1] != "large"):
      throw "Expected a peer IPv4 address and an optional 'large' argument"
    peer := peer-address args[0]
    run-benchmark net.open peer --large=(args.size == 2)
    return
  config := load-wifi-config
  credentials := WifiConfig config
  peer := peer-address (config.get "PEER_IPV4")
  network := wifi.open --ssid=credentials.ssid --password=credentials.password
  run-benchmark network peer --large=(config.get "LARGE_TRANSFER" == true)

peer-address address -> net.SocketAddress:
  if address is not string or not net.IpAddress.is-valid address:
    throw "PEER_IPV4 must be an IPv4 address"
  return net.SocketAddress (net.IpAddress.parse address) TCP-PORT

run-benchmark network/net.Interface peer/net.SocketAddress --large/bool -> none:
  chunk := make-chunk --bytes=4096
  bytes := large ? LARGE-TRANSFER-BYTES : TRANSFER-BYTES
  download-rates := List ROUNDS
  upload-rates := List ROUNDS
  round-trip-times := List ROUNDS
  try:
    print "BENCH_READY peer=$peer bytes_each_way=$bytes"
    ROUNDS.repeat: | index/int |
      round := index + 1
      with-timeout --ms=(2 * ROUND-TIMEOUT-MS):
        socket := network.tcp-connect peer
        try:
          socket.no-delay = true
          download-rates[index] = rate bytes (download socket --bytes=bytes)
          upload-rates[index] = rate bytes (upload socket chunk --bytes=bytes)
          round-trip-times[index] = measure-rtt socket
        finally:
          socket.close
      stats := system.process-stats
      print "BENCH_ROUND round=$round download_kbit_s=$download-rates[index] upload_kbit_s=$upload-rates[index] mean_rtt_us=$round-trip-times[index] free_bytes=$stats[system.STATS-INDEX-SYSTEM-FREE-MEMORY] largest_free_bytes=$stats[system.STATS-INDEX-SYSTEM-LARGEST-FREE]"
  finally:
    network.close
  print "BENCH_SUMMARY rounds=$ROUNDS download_median_kbit_s=$(median download-rates) upload_median_kbit_s=$(median upload-rates) median_mean_rtt_us=$(median round-trip-times)"
  print "BENCH_DONE"

download socket/tcp.Socket --bytes/int -> int:
  start := Time.monotonic-us
  socket.out.write-byte (bytes == LARGE-TRANSFER-BYTES ? LARGE-START-BYTE : START-BYTE) --flush
  read-transfer socket --bytes=bytes
  return Time.monotonic-us - start

upload socket/tcp.Socket chunk/ByteArray --bytes/int -> int:
  start := Time.monotonic-us
  write-transfer socket chunk --bytes=bytes
  if socket.in.read-byte != UPLOAD-ACK: throw "Unexpected TCP upload acknowledgment"
  return Time.monotonic-us - start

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
