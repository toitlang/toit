// Copyright (C) 2026 Toit contributors
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import encoding.tison
import expect show *
import io
import net
import net.x509 as net
import tls

/**
Tests that the client asks for small records (RFC 6066, maximum fragment
  length), so that it doesn't have to buffer records of 16 KB.
*/

EXTENSION-MAX-FRAGMENT-LENGTH ::= 1
// The code for 4096 bytes.
CODE-4096 ::= 4

main:
  network := net.open
  try:
    with-timeout --ms=30_000:
      test-full-handshake network
      test-server-accepts network
      test-resumption network
  finally:
    network.close

test-full-handshake network/net.Client -> none:
  extensions := client-hello-extensions network --session-state=null
  expect-equals #[CODE-4096] extensions[EXTENSION-MAX-FRAGMENT-LENGTH]

// The length is part of the session. If the server accepted it, then the client
// must send it again when it resumes the session.
test-resumption network/net.Client -> none:
  id := ByteArray 32: it
  secret := ByteArray 48: it
  suite := 0xc02f  // TLS_ECDHE_RSA_WITH_AES_128_GCM_SHA256.

  extensions := client-hello-extensions network
      --session-state=(tison.encode [id, #[], secret, suite, CODE-4096])
  expect-equals #[CODE-4096] extensions[EXTENSION-MAX-FRAGMENT-LENGTH]

  extensions = client-hello-extensions network
      --session-state=(tison.encode [id, #[], secret, suite, 0])
  expect-not (extensions.contains EXTENSION-MAX-FRAGMENT-LENGTH)

  // A state from an older version.
  extensions = client-hello-extensions network
      --session-state=(tison.encode [id, #[], secret, suite])
  expect-not (extensions.contains EXTENSION-MAX-FRAGMENT-LENGTH)

test-server-accepts network/net.Client -> none:
  certificate := tls.Certificate SERVER-CERTIFICATE SERVER-KEY
  server-socket := network.tcp-listen 0
  data := ByteArray 20_000: it & 0xff
  server-task := task::
    client := server-socket.accept
    socket := tls.Socket.server client --certificate=certificate
    try:
      socket.out.write data
    finally:
      socket.close
  try:
    tcp-socket := network.tcp-connect "localhost" server-socket.local-address.port
    socket := tls.Socket.client tcp-socket --skip-certificate-validation
    try:
      expect-equals data (socket.in.read-bytes data.size)
      expect-equals tls.SESSION-MODE-TOIT socket.session-mode
      state := tison.decode socket.session-state
      expect-equals CODE-4096 state[4]
    finally:
      socket.close
  finally:
    server-task.cancel
    server-socket.close

/**
Starts a handshake, and returns the extensions of the client's first message.
*/
client-hello-extensions network/net.Client --session-state/ByteArray? -> Map:
  server-socket := network.tcp-listen 0
  client-task := task::
    tcp-socket := network.tcp-connect "localhost" server-socket.local-address.port
    socket := tls.Socket.client tcp-socket --skip-certificate-validation
    try:
      if session-state: socket.session-state = session-state
      // The server closes the connection.
      catch: socket.handshake
    finally:
      socket.close
  client := server-socket.accept
  try:
    reader := client.in
    header := reader.read-bytes 5
    expect-equals 22 header[0]  // A handshake record.
    hello := io.Reader (reader.read-bytes (io.BIG-ENDIAN.uint16 header 3))
    expect-equals 1 hello.read-byte  // A client hello.
    hello.skip 3 + 2 + 32  // The size, the version, and the random bytes.
    hello.skip hello.read-byte  // The session ID.
    hello.skip hello.big-endian.read-uint16  // The cipher suites.
    hello.skip hello.read-byte  // The compression methods.
    extensions := {:}
    remaining := hello.big-endian.read-uint16
    while remaining > 0:
      type := hello.big-endian.read-uint16
      size := hello.big-endian.read-uint16
      extensions[type] = hello.read-bytes size
      remaining -= 4 + size
    return extensions
  finally:
    client.close
    server-socket.close

SERVER-CERTIFICATE ::= net.Certificate.parse SERVER-CERTIFICATE-RAW

// The following certificate was generated with the following command:
//     openssl req -x509 -newkey rsa:2048 -nodes \
//         -keyout server.key -out server.crt -days 36500 \
//         -subj "/C=DK/ST=State/L=City/O=ToitTest/CN=localhost"

SERVER-CERTIFICATE-RAW ::= """
-----BEGIN CERTIFICATE-----
MIIDiTCCAnGgAwIBAgIUK4YtINjbBlNQX/vS3gYzNXYi2kwwDQYJKoZIhvcNAQEL
BQAwUzELMAkGA1UEBhMCREsxDjAMBgNVBAgMBVN0YXRlMQ0wCwYDVQQHDARDaXR5
MREwDwYDVQQKDAhUb2l0VGVzdDESMBAGA1UEAwwJbG9jYWxob3N0MCAXDTI1MDQx
NDA4MzAxM1oYDzIxMjUwMzIxMDgzMDEzWjBTMQswCQYDVQQGEwJESzEOMAwGA1UE
CAwFU3RhdGUxDTALBgNVBAcMBENpdHkxETAPBgNVBAoMCFRvaXRUZXN0MRIwEAYD
VQQDDAlsb2NhbGhvc3QwggEiMA0GCSqGSIb3DQEBAQUAA4IBDwAwggEKAoIBAQDf
boYvC/jUi+v68II6WB5b52ygexqELW7wgFYYE5At/IqDEGKJuF7KAawtp0TgmUx0
IdKu98Ro6ZPxhhjvsix5Hqkn1Aj4DFpDPQ5ldY7dOhT/tLshFWHHxSXUlPDFt9Z/
l4W+ENgS9ix+IiH6Ar7YK4AoOWG9KWW/GOSa6cXbf6+yl3JPP3D6mtgALPpVDo4H
dyuE+S6mZyHPt8QTAna2ERQPBWz34obiYre+XLDwZTQ7FlAeh2hVgECuuKyOGQx+
mQuD246T2ptLN01fthZ7P+mQzAC2d2gJZ1T82WPpzc+T4/uZTxFZpDNhZuTO6c1S
zeIFGTYDFF+nY1rw80G5AgMBAAGjUzBRMB0GA1UdDgQWBBRR/4wWjhedHG+FsatA
mKWsmkuQbzAfBgNVHSMEGDAWgBRR/4wWjhedHG+FsatAmKWsmkuQbzAPBgNVHRMB
Af8EBTADAQH/MA0GCSqGSIb3DQEBCwUAA4IBAQCrGjxeHVXHrjQUtqC98Dzd759c
qpyVZ2zvwFYDpG8T69lM8EpB7T8KlTtN9KQY1icbbjGcxLaSr0zgDVFjMcnBDw5O
38f6pn9NNv8hthbQNvW5aLoQcd2ZLAt+3T5OEPfxncWr6jmQ37NME2fgRsYQrrpW
yDZyl3Rx27BLRO2+Rx48hnJOPNwB2FXKR5NqBvMsOgq58GzmI+MQN6X90Sb72lym
TVIvByko9iN46XPtctS/GKSYbE4b6gXcjQ+O/uMxFZTr7g9dWlDiH2XK1p0GkUao
l9oWaa9ZIMhXPkfOvkT1Mm95KiM15/LyomIzS9lemCdhWBB1OyvXsAQ+126Q
-----END CERTIFICATE-----
"""

SERVER-KEY ::= """
-----BEGIN PRIVATE KEY-----
MIIEvQIBADANBgkqhkiG9w0BAQEFAASCBKcwggSjAgEAAoIBAQDfboYvC/jUi+v6
8II6WB5b52ygexqELW7wgFYYE5At/IqDEGKJuF7KAawtp0TgmUx0IdKu98Ro6ZPx
hhjvsix5Hqkn1Aj4DFpDPQ5ldY7dOhT/tLshFWHHxSXUlPDFt9Z/l4W+ENgS9ix+
IiH6Ar7YK4AoOWG9KWW/GOSa6cXbf6+yl3JPP3D6mtgALPpVDo4HdyuE+S6mZyHP
t8QTAna2ERQPBWz34obiYre+XLDwZTQ7FlAeh2hVgECuuKyOGQx+mQuD246T2ptL
N01fthZ7P+mQzAC2d2gJZ1T82WPpzc+T4/uZTxFZpDNhZuTO6c1SzeIFGTYDFF+n
Y1rw80G5AgMBAAECgf8IBtkJJKWoGUrnJVDU+o6XsL9xa61a8bjP1gTR2pfYxUNZ
h3cbyH0atnDmNorg4Z/M16qFk+xsi9fk7TCe2DFgYB2gijhEGWSs4TIX5O1IF/lX
yTZBKT4HeoxHxj4ShcwV6xm7n0s/TbVPDw4uL9J0lSj7kMsjtr0IbkLoWIeP8eZ2
67XIfvnAho9YEndCpqt7YbhbzXO+kFR09eJLMTqE+WRSYGkazVh53Ibkls3P4UsE
8qWel59XxZj/zjbSmXrV73X/UwMZWZvd7GcUO0ICMCAWgW4B7Xht7swo7GgxiERo
fdZTd5C2NGqe4PDd8aprTo7LuDls0xnfzchhpAECgYEA/++XG1bc8rMz/AqgQLKn
rHoHUNIA1BjC6p2qBl4UXRPN8p4vRww67fPYtkoSRp2u4fXW4NT3l+OrvHKkRjYD
AB1iAneGIPQ2UuKP1SCZ2y0Y/U6dGg8/J8U2JzZH7iIcLA8gkdRmmTwtki3Vx6ta
PkjSllYdUyh2AHQRzNmFWRkCgYEA33zZjvwkdegwFZ5NZjHVfXCkA5a9fh+VM2Iz
z7RRXPQ5V9JA0DzHg2wvbQ98ipKeNQGxa34RwRMAxGRBbUjcFfkAbgFwZWFBsKI1
oZBfPYOkDyFYCLRyoOwxo0F5kWGM/im68WSHzfAp/3AZFxmEGQpbWrFcNiEygmIH
CTGqIaECgYEAktoCtiktNgUlOuVN9lGMbCbIs9MLrqdWkBBPUsAApzeJ4EBrmDSo
S4izPEVcHzCy++x3kyIfvwNfsw2EvNSY/CPf7NJwH9CAqyZcqUm/fkduI0pMUnuV
HVjHLdCzjSv9RjqX0ZUyGZKyA0JRe/QSH9LhImnfAawhqTjwTb4yCWECgYEAytfL
sx6hjS7H7ec3guj6R5dkFinMJdxOlEuukPet3XuBTHd2AksYHu2jgg5LUI7Q73Vw
7gqH3MD9skL4q1M1BvBw9mdx92I1uDcSDGk4OGHyFxWBjK0TWYHnb7DuwQhUax+/
IHfJVx6DT+gTrcaoAf5HemJ+OlcZPAPzNOIR8+ECgYEA6jtHv3IOmBuiSwSdE9Dz
e284uJmUrzb9HI2VI9nmNsJ4cWRucqzzdPrcG7pemG5+goMcTA28EMhA1SXZhg3D
PdJtvTZsQgmyMXy3bc/9r88rqAtPhpTZTo+yyaPnOWZOWJR7sGuKXuLeZ3BAlnmg
ciw7wDd945w/LNWcsVRPsLM=
-----END PRIVATE KEY-----
"""
