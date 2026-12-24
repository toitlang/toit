// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import crypto.aes show *
import crypto.sha show Sha256
import encoding.tison
import expect show *
import io show BIG-ENDIAN
import monitor
import net
import net.tcp
import tls
import tls.session as tls-session

/**
Tests that other tasks can use a TLS socket while it resumes a session.

They have to wait until the handshake is complete.
*/

CHANGE-CIPHER-SPEC ::= #[20, 3, 3, 0, 1, 1]
HANDSHAKE ::= 22

CLIENT-HELLO ::= 1
SERVER-HELLO ::= 2
FINISHED ::= 20

SESSION-ID ::= ByteArray 32: it + 1
MASTER-SECRET ::= ByteArray 48: 200 - it
TLS-RSA-WITH-AES-128-GCM-SHA256 ::= 0x9c

network := net.open

main:
  with-timeout --ms=30_000:
    test: | socket/tls.Socket |
      socket.out.write "world"
    test: | socket/tls.Socket |
      expect-equals "hello" (socket.in.read-string 5)
  network.close

/**
Resumes a session, and calls the $block in the middle of the handshake.
*/
test [block]:
  server := network.tcp-listen 0
  switched := monitor.Latch
  received := monitor.Latch
  server-task := task::
    // The error of the client is more interesting.
    exception := catch: serve server.accept switched received
    if exception: received.set "server: $exception"
  socket := tls.Socket.client (network.tcp-connect "localhost" server.local-address.port)
      --server-name="localhost"
  socket.session-state = tison.encode [SESSION-ID, #[], MASTER-SECRET, TLS-RSA-WITH-AES-128-GCM-SHA256]
  writer := task:: socket.out.write "12345"
  switched.get
  // The client has received everything but the last message of the server.
  sleep --ms=50
  block.call socket
  socket.out.write "."
  expect-equals tls.SESSION-MODE-TOIT socket.session-mode
  expect ((received.get as string).starts-with "12345")
  socket.close
  server.close

/**
Does the server side of a resumed TLS 1.2 handshake (RFC 5246, section 7.3).
Then sends "hello", and receives data until there is a ".".
*/
serve socket/tcp.Socket switched/monitor.Latch received/monitor.Latch -> none:
  hasher := Sha256

  header := socket.in.read-bytes 5
  client-hello := socket.in.read-bytes (BIG-ENDIAN.uint16 header 3)
  expect-equals CLIENT-HELLO client-hello[0]
  hasher.add client-hello
  client-random := client-hello[6..38]
  server-random := ByteArray 32: 100 + it

  server-hello := handshake-message SERVER-HELLO
      #[3, 3] + server-random + #[SESSION-ID.size] + SESSION-ID + #[0, TLS-RSA-WITH-AES-128-GCM-SHA256, 0]
  hasher.add server-hello
  socket.out.write #[HANDSHAKE, 3, 3, 0, server-hello.size] + server-hello + CHANGE-CIPHER-SPEC
  switched.set true
  sleep --ms=200

  keys := prf 40 "key expansion" server-random + client-random
  // The keys and IVs from the perspective of the server.
  session := tls.Session.client socket.in socket.out
  symmetric := tls-session.SymmetricSession_ session socket.out socket.in
      tls-session.KeyData_ --key=keys[16..32] --iv=keys[36..40] --algorithm=ALGORITHM-AES-GCM
      tls-session.KeyData_ --key=keys[0..16] --iv=keys[32..36] --algorithm=ALGORITHM-AES-GCM

  server-finished := handshake-message FINISHED (prf 12 "server finished" hasher.clone.get)
  hasher.add server-finished
  symmetric.write server-finished 0 server-finished.size --type=HANDSHAKE
  symmetric.write "hello" 0 5

  expect-bytes-equal CHANGE-CIPHER-SPEC (socket.in.read-bytes 6)
  expect-bytes-equal
      handshake-message FINISHED (prf 12 "client finished" hasher.get)
      symmetric.read --expected-type=HANDSHAKE

  data := ""
  while not data.contains ".": data += symmetric.read.to-string
  received.set data

handshake-message type/int content/ByteArray -> ByteArray:
  return #[type, 0, 0, content.size] + content

prf size/int label/string seed/ByteArray -> ByteArray:
  return tls-session.pseudo-random-function_ size
      --block-size=Sha256.BLOCK-SIZE
      --secret=MASTER-SECRET
      --label=label
      --seed=seed
      :: Sha256
