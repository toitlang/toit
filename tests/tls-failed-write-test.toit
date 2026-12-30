// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import crypto.aes show *
import crypto.ec
import crypto.hmac show hmac-sha256
import crypto.rsa
import crypto.sha show Sha256
import encoding.base64
import expect show *
import io show BIG-ENDIAN
import monitor
import net
import net.tcp
import net.x509 as net
import tls
import tls.session as tls-session

/**
Tests that nothing can be written to a TLS socket after a write failed.

The failed write may have sent a part of a record. The peer can't decrypt anything
  that comes after it, so later writes must not look successful.

Uses a cipher suite for which MbedTLS encrypts the data.
*/

CHANGE-CIPHER-SPEC ::= #[20, 3, 3, 0, 1, 1]
HANDSHAKE ::= 22

CLIENT-HELLO ::= 1
SERVER-HELLO ::= 2
CERTIFICATE ::= 11
SERVER-KEY-EXCHANGE ::= 12
SERVER-HELLO-DONE ::= 14
CLIENT-KEY-EXCHANGE ::= 16
FINISHED ::= 20

// The size of an uncompressed point of the curve secp256r1.
POINT-SIZE ::= 65

network := net.open

main:
  with-timeout --ms=30_000:
    test-mbedtls
    test-toit
  network.close

test-mbedtls:
  server := network.tcp-listen 0
  done := monitor.Latch
  task::
    socket := server.accept
    handshake socket
    // Don't read anything, so that the client can't write everything.
    done.get
    socket.close
  socket := tls.Socket.client (network.tcp-connect "localhost" server.local-address.port)
      --server-name="localhost"
      --skip-certificate-validation
  socket.handshake
  expect-equals tls.SESSION-MODE-MBED-TLS socket.session-mode

  // This task waits until the first write has failed.
  waiting-error := monitor.Latch
  task::
    sleep --ms=100
    waiting-error.set (catch: socket.out.write "waiting")
  expect-throw DEADLINE-EXCEEDED-ERROR:
    with-timeout --ms=500: socket.out.write (ByteArray 20_000_000)
  expect-not-null waiting-error.get
  expect-not-null (catch: socket.out.write "later")

  done.set true
  socket.close
  server.close

test-toit:
  certificate := tls.Certificate (net.Certificate.parse (base64.decode SERVER-CERTIFICATE)) SERVER-KEY
  server := network.tcp-listen 0
  done := monitor.Latch
  task::
    session := tls.Socket.server server.accept --certificate=certificate
    session.handshake
    // Don't read anything, so that the client can't write everything.
    done.get
    session.close
  socket := tls.Socket.client (network.tcp-connect "localhost" server.local-address.port)
      --server-name="localhost"
      --skip-certificate-validation
  socket.handshake
  expect-equals tls.SESSION-MODE-TOIT socket.session-mode

  waiting-error := monitor.Latch
  task::
    sleep --ms=100
    waiting-error.set (catch: socket.out.write "waiting")
  expect-throw DEADLINE-EXCEEDED-ERROR:
    with-timeout --ms=500: socket.out.write (ByteArray 20_000_000)
  expect-not-null waiting-error.get
  expect-not-null (catch: socket.out.write "later")

  done.set true
  socket.close
  server.close

/**
Does the server side of a full TLS 1.2 handshake (RFC 5246, section 7.3) with
  TLS_ECDHE_RSA_WITH_AES_128_CBC_SHA256.
*/
handshake socket/tcp.Socket -> none:
  hasher := Sha256

  client-hello := read-message socket CLIENT-HELLO hasher
  client-random := client-hello[6..38]
  server-random := ByteArray 32: 100 + it
  write-message socket SERVER-HELLO hasher
      #[3, 3] + server-random + #[0, 0xc0, 0x27, 0]
  der := base64.decode SERVER-CERTIFICATE
  write-message socket CERTIFICATE hasher
      (uint24 der.size + 3) + (uint24 der.size) + der
  // A named curve (3), secp256r1 (23), and the point (RFC 8422, section 5.4).
  key-pair := ec.EcKeyPair.generate
  public-der := key-pair.public-key.der
  point-offset := public-der.size - POINT-SIZE
  parameters := #[3, 0, 23, POINT-SIZE] + public-der[point-offset..]
  signature := (rsa.RsaKey.parse-private SERVER-KEY).sign client-random + server-random + parameters
  // The signature uses rsa_pkcs1_sha256 (0x0401).
  write-message socket SERVER-KEY-EXCHANGE hasher
      parameters + #[4, 1, signature.size >> 8, signature.size & 0xff] + signature
  write-message socket SERVER-HELLO-DONE hasher #[]

  key-exchange := read-message socket CLIENT-KEY-EXCHANGE hasher
  client-key-der := public-der[..point-offset] + key-exchange[5..]
  pre-master-secret := key-pair.compute-shared-secret (ec.EcKey.parse-public client-key-der)
  master-secret := prf 48 pre-master-secret "master secret" client-random + server-random
  keys := prf 96 master-secret "key expansion" server-random + client-random
  client-key := keys[64..80]
  server-mac-key := keys[32..64]
  server-key := keys[80..96]

  // The encrypted message of the client consists of an IV, the message, a MAC and the padding.
  expect-bytes-equal CHANGE-CIPHER-SPEC (socket.in.read-bytes 6)
  header := socket.in.read-bytes 5
  record := socket.in.read-bytes (BIG-ENDIAN.uint16 header 3)
  hasher.add ((AesCbc.decryptor client-key record[..16]).decrypt record[16..])[..16]

  message := handshake-message FINISHED
      prf 12 master-secret "server finished" hasher.get
  // The MAC includes the sequence number 0 and the header of the record.
  mac := hmac-sha256 --key=server-mac-key
      (ByteArray 8) + #[HANDSHAKE, 3, 3, 0, message.size] + message
  iv := ByteArray 16: it
  encrypted := (AesCbc.encryptor server-key iv).encrypt message + mac + (ByteArray 16 --initial=15)
  socket.out.write CHANGE-CIPHER-SPEC
  socket.out.write #[HANDSHAKE, 3, 3, 0, iv.size + encrypted.size] + iv + encrypted

read-message socket/tcp.Socket type/int hasher/Sha256 -> ByteArray:
  header := socket.in.read-bytes 5
  message := socket.in.read-bytes (BIG-ENDIAN.uint16 header 3)
  expect-equals type message[0]
  hasher.add message
  return message

write-message socket/tcp.Socket type/int hasher/Sha256 content/ByteArray -> none:
  message := handshake-message type content
  hasher.add message
  socket.out.write #[HANDSHAKE, 3, 3, message.size >> 8, message.size & 0xff] + message

handshake-message type/int content/ByteArray -> ByteArray:
  return #[type] + (uint24 content.size) + content

uint24 value/int -> ByteArray:
  result := ByteArray 3
  BIG-ENDIAN.put-uint24 result 0 value
  return result

prf size/int secret/ByteArray label/string seed/ByteArray -> ByteArray:
  return tls-session.pseudo-random-function_ size
      --block-size=Sha256.BLOCK-SIZE
      --secret=secret
      --label=label
      --seed=seed
      :: Sha256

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
