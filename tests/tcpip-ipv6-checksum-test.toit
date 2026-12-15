// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import crypto.siphash show siphash
import encoding.hex as hex
import expect show *
import io show BIG-ENDIAN
import net.tcpip.checksum show ipv6-checksum
import net.tcpip.packet show PacketView
import net.tcpip.tcp-isn show initial-sequence
import net.tcpip.tcp-syn-cookie show TcpSynCookies
import net.tcpip.wire.tcp as tcp
import net.tcpip.wire.udp as udp

SOURCE ::= hex.decode "20010db800000001123456789abcdef0"
DESTINATION ::= hex.decode "20010db800000002fedcba9876543210"
SOURCE-PORT ::= 12_345
DESTINATION-PORT ::= 54_321
IPV4-SOURCE ::= #[192, 0, 2, 1]
IPV4-DESTINATION ::= #[192, 0, 2, 2]

main:
  test-ipv6-checksum
  test-tcp
  test-udp
  test-initial-sequence
  test-syn-cookie

test-ipv6-checksum:
  // The expected checksum bytes were calculated with an independent sum of
  // the big-endian words in the IPv6 pseudo-header and message.
  buffer := hex.decode "5a80000000123400016162635a"
  message := PacketView buffer --from=1 --to=(buffer.size - 1)
  expect-equals 0x0979 (ipv6-checksum SOURCE DESTINATION 58 message)
  BIG-ENDIAN.put-uint16 buffer 3 0x0979
  expect-equals 0 (ipv6-checksum SOURCE DESTINATION 58 message)
  expect-throw "INVALID_ARGUMENT":
    ipv6-checksum SOURCE IPV4-DESTINATION 58 message

  // Exercise the nonzero high word of the payload length, an odd trailing
  // byte, and a sum that would overflow an unfolded 32-bit accumulator.
  large := ByteArray 0x2_0003 --initial=0xff
  large[0] = 0x23
  large[large.size - 1] = 0x67
  expect-equals 0xd517 (ipv6-checksum SOURCE DESTINATION 58 (PacketView large))

test-tcp:
  expected := hex.decode "3039d43189abcdef010203045018100005460000abcdef"
  payload := PacketView #[0xab, 0xcd, 0xef]
  flags := tcp.FLAG-ACK | tcp.FLAG-PSH
  bytes := tcp.build SOURCE DESTINATION SOURCE-PORT DESTINATION-PORT
      0x89ab_cdef
      0x0102_0304
      flags
      4096
      payload
  expect-equals expected bytes

  buffer := ByteArray (expected.size + 2) --initial=0x5a
  payload.copy-to buffer --at=(1 + tcp.MINIMUM-HEADER-SIZE)
  tcp.write-header buffer SOURCE DESTINATION SOURCE-PORT DESTINATION-PORT
      0x89ab_cdef
      0x0102_0304
      flags
      4096
      --at=1
      --payload-size=payload.size
  expect-equals (#[0x5a] + expected + #[0x5a]) buffer
  packet := tcp.parse (PacketView buffer --from=1 --to=(buffer.size - 1))
  expect (packet.checksum-valid SOURCE DESTINATION)
  expect-not (packet.checksum-valid SOURCE IPV4-DESTINATION)
  buffer[buffer.size - 2] ^= 1
  expect-not (packet.checksum-valid SOURCE DESTINATION)

test-udp:
  expected := hex.decode "3039d431000bc0f5abcdef"
  payload := PacketView #[0xab, 0xcd, 0xef]
  buffer := ByteArray (expected.size + 2) --initial=0x5a
  udp.write buffer SOURCE DESTINATION SOURCE-PORT DESTINATION-PORT payload --at=1
  expect-equals (#[0x5a] + expected + #[0x5a]) buffer
  packet := udp.parse (PacketView buffer --from=1)
  expect (packet.checksum-valid SOURCE DESTINATION)
  expect-not (packet.checksum-valid SOURCE IPV4-DESTINATION)
  buffer[buffer.size - 2] ^= 1
  expect-not (packet.checksum-valid SOURCE DESTINATION)
  BIG-ENDIAN.put-uint16 buffer 7 0
  expect-not (packet.checksum-valid SOURCE DESTINATION)
  expect (packet.checksum-valid IPV4-SOURCE IPV4-DESTINATION)

  // A computed zero checksum must be transmitted as all ones.
  zero := udp.build SOURCE DESTINATION SOURCE-PORT 0x2ffc (PacketView #[])
  expect-equals (hex.decode "30392ffc0008ffff") zero
  expect ((udp.parse (PacketView zero)).checksum-valid SOURCE DESTINATION)

test-initial-sequence:
  key := ByteArray 16: it
  ipv4-tuple := hex.decode "c00002013039c0000202d431"
  ipv6-tuple := hex.decode "20010db800000001123456789abcdef0303920010db800000002fedcba9876543210d431"
  expected-v4 := BIG-ENDIAN.uint32 (siphash ipv4-tuple key --output-length=8) 0
  expected-v6 := BIG-ENDIAN.uint32 (siphash ipv6-tuple key --output-length=8) 0
  expect-equals expected-v4 (initial-sequence key IPV4-SOURCE SOURCE-PORT IPV4-DESTINATION DESTINATION-PORT 0)
  expect-equals expected-v6 (initial-sequence key SOURCE SOURCE-PORT DESTINATION DESTINATION-PORT 0)
  expect-equals ((expected-v6 + 1) & 0xffff_ffff)
      initial-sequence key SOURCE SOURCE-PORT DESTINATION DESTINATION-PORT 4
  expect-throw "INVALID_ARGUMENT":
    initial-sequence key SOURCE SOURCE-PORT IPV4-DESTINATION DESTINATION-PORT 0

test-syn-cookie:
  key := ByteArray 16: it
  cookies := TcpSynCookies (:: key)
  remote-sequence := 0x1234_5678
  cookie := cookies.generate 1 SOURCE DESTINATION SOURCE-PORT DESTINATION-PORT remote-sequence 1440 0
  ack := (cookie.initial-sequence + 1) & 0xffff_ffff
  sequence := remote-sequence + 1
  validation := cookies.validate 1 SOURCE DESTINATION SOURCE-PORT DESTINATION-PORT ack sequence 0
  expect validation.valid
  expect-equals 1440 validation.peer-mss
  expect-equals remote-sequence validation.remote-initial-sequence

  other := DESTINATION.copy
  other[15] ^= 1
  expect-not (cookies.validate 1 SOURCE other SOURCE-PORT DESTINATION-PORT ack sequence 0).valid
  expect-not (cookies.validate 1 IPV4-SOURCE IPV4-DESTINATION SOURCE-PORT DESTINATION-PORT ack sequence 0).valid
  expect-throw "INVALID_ARGUMENT":
    cookies.generate 1 SOURCE IPV4-DESTINATION SOURCE-PORT DESTINATION-PORT remote-sequence 1440 0
