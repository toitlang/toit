// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import crypto.aes show ALGORITHM-AES-GCM
import crypto.sha show Sha256
import encoding.tison
import expect show *
import io
import io show BIG-ENDIAN
import monitor
import net
import net.tcp
import net.x509 as net
import tls
import tls.session as tls-session

/**
Tests timeouts, cancelation, closing and session tickets of TLS sessions with
  servers that run in the same process.
*/

network := net.open
certificate := tls.Certificate (net.Certificate.parse SERVER-CERTIFICATE-RAW) SERVER-KEY

main:
  with-timeout --ms=60_000:
    test-idle-read
    test-canceled-read
    test-interrupted-record
    test-interrupted-write
    test-resume-silent-server
    test-close-during-handshake
    test-close-during-resume
    test-close-during-handshake-in-canceled-task
    test-renewed-ticket
  network.close

/** Runs the $block with a port on which $handler gets all connections. */
with-server handler/Lambda [block] -> none:
  server := network.tcp-listen 0
  accept-task := task --background::
    while true:
      client := server.accept
      if client:
        task --background::
          catch: handler.call client
  try:
    block.call server.local-address.port
  finally:
    accept-task.cancel
    server.close

connect port/int --timeout/Duration=(Duration --s=5) -> tls.Socket:
  return tls.Socket.client (network.tcp-connect "localhost" port)
      --server-name="localhost"
      --skip-certificate-validation
      --handshake-timeout=timeout

echo socket/tcp.Socket -> none:
  session := tls.Socket.server socket --certificate=certificate
  while data := session.in.read: session.out.write data
  session.close

with-echo-connection [block] -> none:
  with-server (:: echo it): | port |
    socket := connect port
    socket.out.write "hello"
    expect-equals "hello" socket.in.read.to-string
    block.call socket
    socket.close

expect-echo socket/tls.Socket -> none:
  socket.out.write "again"
  expect-equals "again" socket.in.read.to-string

test-idle-read:
  with-echo-connection: | socket/tls.Socket |
    3.repeat:
      expect-throw DEADLINE-EXCEEDED-ERROR:
        with-timeout --ms=50: socket.in.read
      expect-echo socket

test-canceled-read:
  with-echo-connection: | socket/tls.Socket |
    done := monitor.Latch
    reader := task::
      try:
        socket.in.read
      finally:
        critical-do: done.set null
    sleep --ms=50
    reader.cancel
    done.get
    expect-echo socket

/** A read that ends in the middle of a record can't be continued. */
test-interrupted-record:
  keys := TestKeys
  pipe := TestPipe
  session := keys.client-session pipe
  pipe.incoming.add #[23, 3, 3, 0, 100, 1, 2, 3]
  expect-throw DEADLINE-EXCEEDED-ERROR:
    with-timeout --ms=50: session.read
  expect-equals tls.SESSION-MODE-CLOSED session.mode
  expect pipe.closed

/** The peer can't make sense of the data that follows half a record. */
test-interrupted-write:
  keys := TestKeys
  pipe := TestPipe
  session := keys.client-session pipe
  pipe.block-writes = true
  expect-throw DEADLINE-EXCEEDED-ERROR:
    with-timeout --ms=50: session.write "hello"
  expect-equals tls.SESSION-MODE-CLOSED session.mode
  expect pipe.closed

test-resume-silent-server:
  with-server (:: sleep --ms=20_000): | port |
    socket := connect port --timeout=(Duration --ms=200)
    socket.session-state = TestKeys.session-state #[1, 2, 3]
    // The handshake must end by itself, and not because of a timeout around it.
    duration := Duration.of:
      with-timeout --ms=5_000:
        expect-throw DEADLINE-EXCEEDED-ERROR: socket.handshake
    expect duration < (Duration --s=3)
    socket.close

test-close-during-handshake --state/ByteArray?=null:
  with-server (:: sleep --ms=20_000): | port |
    2.repeat:
      socket := connect port --timeout=(Duration --s=30)
      if state: socket.session-state = state
      errors := monitor.Channel 2
      2.repeat:
        task::
          error := catch: socket.handshake
          errors.send (error or "no error")
      sleep --ms=100
      socket.close
      with-timeout --ms=5_000:
        2.repeat: expect-not-equals "no error" errors.receive
      expect-equals 0 tls-session.tls-group-client_.users_

test-close-during-resume:
  test-close-during-handshake --state=(TestKeys.session-state #[1, 2, 3])

test-close-during-handshake-in-canceled-task:
  with-server (:: sleep --ms=20_000): | port |
    socket := connect port --timeout=(Duration --s=30)
    result := monitor.Latch
    task:: result.set ((catch: socket.handshake) or "no error")
    closer := task::
      try:
        sleep --ms=20_000
      finally:
        socket.close
    sleep --ms=100
    closer.cancel
    with-timeout --ms=5_000: expect-not-equals "no error" result.get
    expect-equals 0 tls-session.tls-group-client_.users_

/**
Resumes a session with a server that renews the ticket each time.
*/
test-renewed-ticket:
  tickets := [#[1, 2, 3], #[4, 5, 6, 7, 8, 9, 10], #[], #[42]]
  received := []
  handler := :: | socket/tcp.Socket |
    // The number of connections so far decides which ticket is next.
    received.add (resume-server_ socket tickets[received.size + 1])
  with-server handler: | port |
    state := TestKeys.session-state tickets[0]
    3.repeat:
      socket := connect port
      socket.session-state = state
      socket.handshake
      expect socket.session-resumed
      expect-equals "hello" socket.in.read.to-string
      state = socket.session-state
      socket.close
    // An empty ticket means that the old one stays valid.
    expect-equals [tickets[0], tickets[1], tickets[1]] received
    expect-equals tickets[3] (tison.decode state)[1]

/**
Does the server side of an abbreviated TLS 1.2 handshake (RFC 5077, figure 2),
  and then sends "hello".

Returns the ticket that the client sent.
*/
resume-server_ socket/tcp.Socket new-ticket/ByteArray -> ByteArray:
  hasher := Sha256
  hello := read-record_ socket.in
  hasher.add hello
  client-random := hello[6..38]
  session-id := hello[39..39 + hello[38]]
  // Skip the session id, one cipher suite, the compression method, and the size.
  index := 39 + session-id.size + 4 + 2 + 2
  ticket/ByteArray? := null
  while index < hello.size:
    size := BIG-ENDIAN.uint16 hello index + 2
    if (BIG-ENDIAN.uint16 hello index) == 35: ticket = hello[index + 4..index + 4 + size]
    index += 4 + size

  server-random := ByteArray 32: it
  server-hello := handshake-message_ 2
      #[3, 3] + server-random + #[session-id.size] + session-id + #[0xc0, 0x2f, 0] + #[0, 4, 0, 35, 0, 0]
  new-session-ticket := handshake-message_ 4
      #[0, 0, 1, 0, 0, new-ticket.size] + new-ticket
  hasher.add server-hello
  hasher.add new-session-ticket
  [server-hello, new-session-ticket].do:
    socket.out.write #[22, 3, 3, 0, it.size] + it
  socket.out.write #[20, 3, 3, 0, 1, 1]

  key-data := prf_ 40 "key expansion" server-random + client-random
  // The keys and IVs from the perspective of the server.
  session := tls.Session.client socket.in socket.out
  symmetric := tls-session.SymmetricSession_ session socket.out socket.in
      tls-session.KeyData_ --key=key-data[16..32] --iv=key-data[36..40] --algorithm=ALGORITHM-AES-GCM
      tls-session.KeyData_ --key=key-data[0..16] --iv=key-data[32..36] --algorithm=ALGORITHM-AES-GCM
  finished := handshake-message_ 20 (prf_ 12 "server finished" hasher.clone.get)
  symmetric.write finished 0 finished.size --type=22
  hasher.add finished

  expect-bytes-equal #[20, 3, 3, 0, 1, 1] (socket.in.read-bytes 6)
  client-finished := handshake-message_ 20 (prf_ 12 "client finished" hasher.get)
  expect-bytes-equal client-finished (symmetric.read --expected-type=22)
  symmetric.write "hello" 0 5
  return ticket

read-record_ reader/io.Reader -> ByteArray:
  header := reader.read-bytes 5
  return reader.read-bytes (BIG-ENDIAN.uint16 header 3)

handshake-message_ type/int content/ByteArray -> ByteArray:
  return #[type, 0, 0, content.size] + content

prf_ size/int label/string seed/ByteArray -> ByteArray:
  return tls-session.pseudo-random-function_ size
      --block-size=Sha256.BLOCK-SIZE
      --secret=TestKeys.MASTER-SECRET
      --label=label
      --seed=seed
      :: Sha256

class TestKeys:
  static MASTER-SECRET ::= ByteArray 48: it

  static session-state ticket/ByteArray -> ByteArray:
    return tison.encode [#[], ticket, MASTER-SECRET, 0xc02f]

  key-data_:
    return tls-session.KeyData_
        --key=(ByteArray 16)
        --iv=(ByteArray 4)
        --algorithm=ALGORITHM-AES-GCM

  /** Returns a session that has done its handshake. */
  client-session pipe/TestPipe -> tls.Session:
    reader := TestReader pipe
    writer := TestWriter pipe
    session := tls.Session.client reader writer
    session.state-bits_ |= tls.Session.HANDSHAKE-ATTEMPTED_
    session.symmetric-session_ = tls-session.SymmetricSession_ session writer reader key-data_ key-data_
    return session

class TestPipe:
  incoming/Deque ::= Deque
  block-writes/bool := false
  closed/bool := false

class TestReader extends io.CloseableReader:
  pipe_/TestPipe
  constructor .pipe_:
  read_ -> ByteArray?:
    while pipe_.incoming.is-empty: sleep --ms=5
    return pipe_.incoming.remove-first
  close_ -> none: pipe_.closed = true

class TestWriter extends io.CloseableWriter:
  pipe_/TestPipe
  constructor .pipe_:
  try-write_ data/io.Data from/int to/int -> int:
    while pipe_.block-writes: sleep --ms=5
    return to - from
  close_ -> none:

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
