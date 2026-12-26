// Copyright (C) 2019 Toitware ApS.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import coap
import coap.tcp as coap
import coap.message as coap
import coap.option as coap
import expect show *
import io
import monitor

// Inject known token id, as the token is random.
TOKEN-ID_ ::= ByteArray 4: it + 42

expect-exception exception [code]:
  expect-equals
    exception
    catch code

main:
  test-get
  test-observe
  test-settings-message
  test-error-result
  test-timeout-while-reading
  test-payload-read-without-end
  test-unread-payload
  test-unread-pending-response
  test-canceled-observe
  test-observe-sequence-numbers
  test-observe-not-supported
  test-stop-observing
  test-cancel-observing --in-callback
  test-cancel-observing --no-in-callback
  test-cancel-observing-ignored
  test-ping
  test-empty-payload

test-get:
  socket := TestSocket
  client := coap.Client
    coap.TcpTransport socket --send-csm=false

  // Test the empty path/response.
  socket.instruct
    #[4, 1, 42, 43, 44, 45]
    #[0b0000_0100, 69, 42, 43, 44, 45]

  msg := client.get "/" --token-id=TOKEN-ID_
  expect-equals coap.CODE-CONTENT msg.code
  expect-equals "" msg.read-payload.to-string

  // Test with path and content.
  socket.instruct
    #[0b0100_0100, 1, 42, 43, 44, 45, 177, 97, 1, 98]
    #[0b0110_0100, 69, 42, 43, 44, 45, 255, 72, 101, 108, 108, 111]

  msg = client.get "/a/b" --token-id=TOKEN-ID_
  expect-equals coap.CODE-CONTENT msg.code
  expect-equals "Hello" msg.read-payload.to-string

  client.close

test-observe:
  socket := TestSocket
  client := coap.Client
    coap.TcpTransport socket --send-csm=false

  // Test observe two notifications and a "stop".
  socket.instruct
    #[0b0001_0100, 1, 42, 43, 44, 45, 96]
    #[0b0011_0100, 69, 42, 43, 44, 45, 96, 0xff, 97,
      0b0100_0100, 69, 42, 43, 44, 45, 97, 1, 0xff, 98,
      0b0000_0100, coap.CODE-NOT-FOUND, 42, 43, 44, 45]

  response := ""
  expect-exception "COAP ERROR 132: ":
    client.observe "/" --token-id=TOKEN-ID_:
      expect-equals coap.CODE-CONTENT it.code
      response += it.read-payload.to-string
  expect-equals "ab" response

  client.close

test-settings-message:
  socket := TestSocket

  // Expect configuration package.
  socket.instruct
    #[0b0000_0000, 0b1110_0001]
    #[0b0000_0100, 0b1110_0001, 42, 43, 44, 45]

  client := coap.Client
    coap.TcpTransport socket

  // Follow up with a simple req/res.
  socket.instruct
    #[4, 1, 42, 43, 44, 45]
    #[0b0000_0100, 69, 42, 43, 44, 45]

  msg := client.get "/" --token-id=TOKEN-ID_
  expect-equals coap.CODE-CONTENT msg.code
  expect-equals "" msg.read-payload.to-string

  client.close

test-error-result:
  socket := TestSocket
  client := coap.Client
    coap.TcpTransport socket --send-csm=false

  // Test the empty path/response.
  socket.instruct
    #[4, 1, 42, 43, 44, 45]
    #[0b0110_0100, 0b101_00000, 42, 43, 44, 45,
      255, 72, 101, 108, 108, 111]

  e := catch: client.get "/" --token-id=TOKEN-ID_
  expect-equals "COAP ERROR 160: Hello" e

  client.close

test-timeout-while-reading:
  socket := TestSocket
  client := coap.Client
    coap.TcpTransport socket --send-csm=false

  socket.instruct
    #[4, 1, 42, 43, 44, 45]
    #[0b0110_0100, 69, 42, 43, 44, 45, 255]

  r := client.get "/" --token-id=TOKEN-ID_
  e := catch:
    with-timeout --ms=10:
      r.read-payload
  expect-equals "DEADLINE_EXCEEDED" e

  socket.instruct
    #[4, 1, 42, 43, 44, 45]
    #[]

  // The transport should be closed by now.
  e = catch: client.get "/" --token-id=TOKEN-ID_
  expect-equals "TRANSPORT_CLOSED" e

/// The end of the payload isn't requested, but all its bytes are read.
test-payload-read-without-end:
  socket := TestSocket
  client := coap.Client
    coap.TcpTransport socket --send-csm=false

  2.repeat:
    socket.instruct
      #[4, 1, 42, 43, 44, 45]
      #[0b0110_0100, 69, 42, 43, 44, 45, 255, 72, 101, 108, 108, 111]
    with-timeout --ms=5_000:
      msg := client.get "/" --token-id=TOKEN-ID_
      expect-equals "Hello" (msg.payload.read-string 5)

  client.close

test-unread-payload:
  socket := TestSocket
  client := coap.Client
    coap.TcpTransport socket --send-csm=false

  socket.instruct
    #[0b0001_0100, 1, 42, 43, 44, 45, 96]
    #[0b0011_0100, 69, 42, 43, 44, 45, 96, 0xff, 97]
  expect-exception "CALLBACK_ERROR":
    client.stream (observe-message client) --token-id=TOKEN-ID_:
      throw "CALLBACK_ERROR"

  expect-usable client socket
  client.close

test-unread-pending-response:
  socket := TestSocket
  client := coap.Client
    coap.TcpTransport socket --send-csm=false

  socket.instruct
    #[0b0001_0100, 1, 42, 43, 44, 45, 96]
    #[0b0011_0100, 69, 42, 43, 44, 45, 96, 0xff, 97,
      0b0100_0100, 69, 42, 43, 44, 45, 97, 1, 0xff, 98]
  expect-exception "CALLBACK_ERROR":
    client.stream (observe-message client) --token-id=TOKEN-ID_:
      expect-equals "a" it.read-payload.to-string
      // Give the client time to receive the second response.
      sleep --ms=20
      throw "CALLBACK_ERROR"

  expect-usable client socket
  client.close

/// Canceling the task ends the session, and doesn't block the client.
test-canceled-observe:
  socket := TestSocket
  client := coap.Client
    coap.TcpTransport socket --send-csm=false

  // The second response is for the ended session.
  socket.instruct
    #[0b0001_0100, 1, 42, 43, 44, 45, 96]
    #[0b0011_0100, 69, 42, 43, 44, 45, 96, 0xff, 97,
      0b0100_0100, 69, 42, 43, 44, 45, 97, 1, 0xff, 98]
  in-callback := monitor.Latch
  done := monitor.Latch
  observe-task := task::
    try:
      client.stream (observe-message client) --token-id=TOKEN-ID_:
        in-callback.set true
        sleep --ms=10_000
    finally:
      critical-do: done.set true
  with-timeout --ms=5_000: in-callback.get
  observe-task.cancel
  with-timeout --ms=5_000: done.get

  // Uses the same token.
  expect-usable client socket
  client.close

/// Servers can start with any sequence number, and can skip some.
test-observe-sequence-numbers:
  socket := TestSocket
  client := coap.Client
    coap.TcpTransport socket --send-csm=false

  socket.instruct
    #[0b0001_0100, 1, 42, 43, 44, 45, 96]
    #[0b0100_0100, 69, 42, 43, 44, 45, 97, 12, 0xff, 97,
      0b0101_0100, 69, 42, 43, 44, 45, 98, 1, 0, 0xff, 98,
      0b0011_0100, 69, 42, 43, 44, 45, 96, 0xff, 99,
      0b0000_0100, coap.CODE-NOT-FOUND, 42, 43, 44, 45]

  response := ""
  expect-exception "COAP ERROR 132: ":
    client.observe "/" --token-id=TOKEN-ID_:
      response += it.read-payload.to-string
  expect-equals "abc" response

  client.close

test-observe-not-supported:
  socket := TestSocket
  client := coap.Client
    coap.TcpTransport socket --send-csm=false

  socket.instruct
    #[0b0001_0100, 1, 42, 43, 44, 45, 96]
    #[0b0010_0100, 69, 42, 43, 44, 45, 0xff, 97]
  expect-exception "OBSERVE_FAILED":
    client.observe "/" --token-id=TOKEN-ID_: unreachable

  expect-usable client socket
  client.close

/// The server finds the observation by its token.
test-stop-observing:
  socket := TestSocket
  client := coap.Client
    coap.TcpTransport socket --send-csm=false

  socket.instruct
    #[0b0001_0100, 1, 42, 43, 44, 45, 96]
    #[0b0011_0100, 69, 42, 43, 44, 45, 96, 0xff, 97]
  // A notification is on its way when the client unsubscribes.
  task:: socket.instruct
    #[0b0010_0100, 1, 42, 43, 44, 45, 97, 1]
    #[0b0100_0100, 69, 42, 43, 44, 45, 97, 1, 0xff, 98,
      0b0010_0100, 69, 42, 43, 44, 45, 0xff, 99]
  with-timeout --ms=5_000:
    expect-equals "a" (first-notification client)

  expect-usable client socket
  client.close

/// The server must stop sending notifications if the task is canceled.
test-cancel-observing --in-callback/bool:
  socket := TestSocket
  client := coap.Client
    coap.TcpTransport socket --send-csm=false

  socket.instruct
    #[0b0001_0100, 1, 42, 43, 44, 45, 96]
    #[0b0011_0100, 69, 42, 43, 44, 45, 96, 0xff, 97]
  received := monitor.Latch
  done := monitor.Latch
  observe-task := task::
    try:
      client.observe "/" --token-id=TOKEN-ID_:
        received.set it.read-payload.to-string
        if in-callback: sleep --ms=10_000
    finally:
      critical-do: done.set true
  expect-equals "a" (with-timeout --ms=5_000: received.get)
  sleep --ms=10
  observe-task.cancel
  with-timeout --ms=5_000:
    socket.instruct
      #[0b0010_0100, 1, 42, 43, 44, 45, 97, 1]
      #[0b0010_0100, 69, 42, 43, 44, 45, 0xff, 99]
    done.get

  expect-usable client socket
  client.close

/// The task must end, even if the server continues to send notifications.
test-cancel-observing-ignored:
  socket := NotifyingSocket
  client := coap.Client --max-progress-delay=(Duration --ms=200)
    coap.TcpTransport socket --send-csm=false

  received := monitor.Latch
  done := monitor.Latch
  observe-task := task::
    try:
      client.observe "/" --token-id=TOKEN-ID_:
        received.set it.read-payload.to-string
    finally:
      critical-do: done.set true
  expect-equals "a" (with-timeout --ms=5_000: received.get)
  observe-task.cancel
  with-timeout --ms=5_000: done.get
  expect-not client.is-closed
  client.close

first-notification client/coap.Client -> string:
  client.observe "/" --token-id=TOKEN-ID_:
    return it.read-payload.to-string
  unreachable

/// Servers close the connection if a ping isn't answered.
test-ping:
  socket := TestSocket
  client := coap.Client
    coap.TcpTransport socket --send-csm=false

  socket.instruct
    #[4, 1, 42, 43, 44, 45]
    #[0b0000_0010, 0b1110_0010, 7, 8]
  task:: socket.instruct
    #[0b0000_0010, 0b1110_0011, 7, 8]
    #[0b0010_0100, 69, 42, 43, 44, 45, 255, 72]
  with-timeout --ms=5_000:
    msg := client.get "/" --token-id=TOKEN-ID_
    expect-equals "H" msg.read-payload.to-string

  expect-usable client socket
  client.close

/// A payload marker must be followed by a payload.
test-empty-payload:
  socket := TestSocket
  client := coap.Client
    coap.TcpTransport socket --send-csm=false

  socket.instruct
    #[0b0010_0100, 2, 42, 43, 44, 45, 177, 97]
    #[0b0000_0100, 68, 42, 43, 44, 45]
  msg := client.post "/a" #[] --token-id=TOKEN-ID_
  expect-equals 68 msg.code

  client.close

observe-message client/coap.Client -> coap.Message:
  msg := client.new-message
  msg.code = coap.CODE-GET
  msg.options.add (coap.Option.uint coap.OPTION-OBSERVE 0)
  return msg

expect-usable client/coap.Client socket/TestSocket:
  socket.instruct
    #[4, 1, 42, 43, 44, 45]
    #[0b0010_0100, 69, 42, 43, 44, 45, 255, 72]
  with-timeout --ms=5_000:
    msg := client.get "/" --token-id=TOKEN-ID_
    expect-equals "H" msg.read-payload.to-string

class TestSocket extends Object with io.CloseableInMixin io.CloseableOutMixin:
  coordinator_ := TestSocketCoordinator_

  // Ignore value, as it's only relevant if the implementation has Nagle implemented.
  no-delay -> bool: return false
  no-delay= value/bool -> none: // Do nothing.

  instruct expect/ByteArray return-value/ByteArray:
    coordinator_.instruct expect return-value

  read_ -> ByteArray?:
    return coordinator_.read

  try-write_ bytes/ByteArray? from/int to/int -> int:
    return coordinator_.write bytes from to

  close -> none:
    coordinator_.close

  close-writer_ -> none:
    // TODO(florian): should we do something here?

  close-reader_ -> none:
    coordinator_.close

/// Ignores all requests, and sends notifications for ever.
class NotifyingSocket extends TestSocket:
  is-closed_ := false

  read_ -> ByteArray?:
    sleep --ms=20
    return is-closed_ ? null : #[0b0011_0100, 69, 42, 43, 44, 45, 96, 0xff, 97]

  try-write_ bytes/ByteArray? from/int to/int -> int:
    return to - from

  close -> none:
    is-closed_ = true

monitor TestSocketCoordinator_:
  expect_ := null
  return-value_ := null

  closed_ := false

  instruct expect/ByteArray return-value/ByteArray:
    await: not expect_ and not return-value_
    expect_ = expect
    return-value_ = return-value

  close: closed_ = true

  write data from to:
    if from == to: return 0
    await: closed_ or expect_
    expect-bytes-equal
      expect_
      data.copy from to
    expect_ = null
    return to - from

  read:
    await: closed_ or (expect_ == null and return-value_)
    if closed_: return null
    r := return-value_
    return-value_ = null
    return ByteArray r.size: r[it]
