// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import encoding.base64
import expect show *
import io
import io show BIG-ENDIAN
import net
import net.tcp
import tls

/**
Tests that the client accepts certificate chains of up to 16 KB.
*/

HANDSHAKE ::= 22
SERVER-HELLO ::= 2
CERTIFICATE ::= 11

network := net.open

main:
  with-timeout --ms=30_000:
    [1, 8, 12, 17].do: test --certificates=it
  network.close

test --certificates/int:
  server := network.tcp-listen 0
  server-task := task::
    socket := server.accept
    // Skip the client hello.
    header := socket.in.read-bytes 5
    socket.in.skip (BIG-ENDIAN.uint16 header 3)

    // Picks TLS_ECDHE_RSA_WITH_AES_128_GCM_SHA256, without session or extensions.
    server-hello := #[3, 3] + (ByteArray 32) + #[0, 0xc0, 0x2f, 0]
    chain := io.Buffer
    der := base64.decode SERVER-CERTIFICATE
    certificates.repeat: chain.write (uint24 der.size) + der
    write-message socket SERVER-HELLO server-hello
    write-message socket CERTIFICATE (uint24 chain.size) + chain.bytes
    // The client has to read everything before the connection ends.
    socket.out.close
    while socket.in.read: null
    socket.close

  socket := tls.Socket.client (network.tcp-connect "localhost" server.local-address.port)
      --server-name="localhost"
      --skip-certificate-validation
  // The client has accepted the certificates if it waits for the next message.
  expect-throw io.Reader.UNEXPECTED-END-OF-READER: socket.handshake
  socket.close
  server.close

uint24 value/int -> ByteArray:
  result := ByteArray 3
  BIG-ENDIAN.put-uint24 result 0 value
  return result

write-message socket/tcp.Socket type/int content/ByteArray -> none:
  size := 4 + content.size
  socket.out.write #[HANDSHAKE, 3, 3, size >> 8, size & 0xff, type] + (uint24 content.size) + content

// The following certificate was generated with the following command:
//     openssl req -x509 -newkey rsa:2048 -nodes \
//         -keyout server.key -out server.crt -days 36500 \
//         -subj "/C=DK/ST=State/L=City/O=ToitTest/CN=localhost"
SERVER-CERTIFICATE ::= """
MIIDiTCCAnGgAwIBAgIUK4YtINjbBlNQX/vS3gYzNXYi2kwwDQYJKoZIhvcNAQEL\
BQAwUzELMAkGA1UEBhMCREsxDjAMBgNVBAgMBVN0YXRlMQ0wCwYDVQQHDARDaXR5\
MREwDwYDVQQKDAhUb2l0VGVzdDESMBAGA1UEAwwJbG9jYWxob3N0MCAXDTI1MDQx\
NDA4MzAxM1oYDzIxMjUwMzIxMDgzMDEzWjBTMQswCQYDVQQGEwJESzEOMAwGA1UE\
CAwFU3RhdGUxDTALBgNVBAcMBENpdHkxETAPBgNVBAoMCFRvaXRUZXN0MRIwEAYD\
VQQDDAlsb2NhbGhvc3QwggEiMA0GCSqGSIb3DQEBAQUAA4IBDwAwggEKAoIBAQDf\
boYvC/jUi+v68II6WB5b52ygexqELW7wgFYYE5At/IqDEGKJuF7KAawtp0TgmUx0\
IdKu98Ro6ZPxhhjvsix5Hqkn1Aj4DFpDPQ5ldY7dOhT/tLshFWHHxSXUlPDFt9Z/\
l4W+ENgS9ix+IiH6Ar7YK4AoOWG9KWW/GOSa6cXbf6+yl3JPP3D6mtgALPpVDo4H\
dyuE+S6mZyHPt8QTAna2ERQPBWz34obiYre+XLDwZTQ7FlAeh2hVgECuuKyOGQx+\
mQuD246T2ptLN01fthZ7P+mQzAC2d2gJZ1T82WPpzc+T4/uZTxFZpDNhZuTO6c1S\
zeIFGTYDFF+nY1rw80G5AgMBAAGjUzBRMB0GA1UdDgQWBBRR/4wWjhedHG+FsatA\
mKWsmkuQbzAfBgNVHSMEGDAWgBRR/4wWjhedHG+FsatAmKWsmkuQbzAPBgNVHRMB\
Af8EBTADAQH/MA0GCSqGSIb3DQEBCwUAA4IBAQCrGjxeHVXHrjQUtqC98Dzd759c\
qpyVZ2zvwFYDpG8T69lM8EpB7T8KlTtN9KQY1icbbjGcxLaSr0zgDVFjMcnBDw5O\
38f6pn9NNv8hthbQNvW5aLoQcd2ZLAt+3T5OEPfxncWr6jmQ37NME2fgRsYQrrpW\
yDZyl3Rx27BLRO2+Rx48hnJOPNwB2FXKR5NqBvMsOgq58GzmI+MQN6X90Sb72lym\
TVIvByko9iN46XPtctS/GKSYbE4b6gXcjQ+O/uMxFZTr7g9dWlDiH2XK1p0GkUao\
l9oWaa9ZIMhXPkfOvkT1Mm95KiM15/LyomIzS9lemCdhWBB1OyvXsAQ+126Q\
"""
