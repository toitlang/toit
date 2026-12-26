// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

/**
A message for which there isn't enough memory must not delay timers.

The task that would release the memory might wait for one. The tasks of the SDK that
  try again when there isn't enough memory otherwise did that forever, without ever
  waiting, and the process neither recovered nor ended.
*/

import expect show *
import rpc
import rpc.broker show RpcBroker

HEAP ::= 200_000

PROCEDURE-FILL ::= 1_000
PROCEDURE-SIZE ::= 1_001
PROCEDURE-END  ::= 1_002

ballast/Cell? := null

class Cell:
  next/any
  data/any
  constructor .next .data=null:

fill-memory -> none:
  [10_000, 1_000, 100].do: | size/int |
    catch: while true: ballast = Cell ballast (ByteArray size)
  catch: while true: ballast = Cell ballast

main:
  provider := (spawn:: run-provider).id
  // Wait until the provider is installed.
  with-timeout --ms=10_000:
    while (catch: rpc.invoke provider PROCEDURE-SIZE []): sleep --ms=10

  is-blocked-message-handled := false
  task::
    // Arrives when the memory of the provider is full. It can't be decoded then.
    sleep --ms=100
    size := with-timeout --ms=20_000: rpc.invoke provider PROCEDURE-SIZE (List 10: List 300)
    expect-equals 10 size
    is-blocked-message-handled = true

  // The provider can't send the result until its other task has released the memory.
  exception := catch: with-timeout --ms=20_000:
    expect-equals 3 (rpc.invoke provider PROCEDURE-FILL null).size
  expect (not exception or exception == "OUT_OF_MEMORY")
  with-timeout --ms=20_000:
    while not is-blocked-message-handled: sleep --ms=10
  expect-equals 2 (rpc.invoke provider PROCEDURE-SIZE [1, 2])
  rpc.invoke provider PROCEDURE-END null

run-provider -> none:
  set-max-heap-size_ HEAP
  broker := RpcBroker
  broker.register-procedure PROCEDURE-SIZE:: | arguments _ _ | arguments.size
  broker.register-procedure PROCEDURE-FILL:: | _ |
    fill-memory
    [1, 2, "result"]
  is-done := false
  broker.register-procedure PROCEDURE-END:: is-done = true
  broker.install
  // Releases the memory after a while.
  while not is-done:
    catch: sleep --ms=500
    ballast = null
