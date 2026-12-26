// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

/**
A process that provides remote procedures survives a lack of memory, and the
  caller gets an answer.

The task that processes the requests creates and sends the reply, and then waits
  for other requests. All of that needs memory. An exception ended the process.
*/

import expect show *
import rpc
import rpc.broker show RpcBroker

HEAP ::= 200_000

PROCEDURE-FILL ::= 1_000
PROCEDURE-OK   ::= 1_001

ballast/Cell? := null

class Cell:
  next/any
  data/any
  constructor .next .data=null:

/** Fills the heap, except for about $free bytes. */
fill-memory --free/int -> none:
  reserve/ByteArray? := ByteArray free
  [10_000, 1_000, 100].do: | size/int |
    catch: while true: ballast = Cell ballast (ByteArray size)
  // Without other objects, so that nearly nothing is left.
  catch: while true: ballast = Cell ballast
  reserve = null

main:
  // If one of the processes ends because of an exception, then this program ends with
  // an error, too.
  for free := 100; free < 700; free += 40: spawn:: run free

run free/int -> none:
  set-max-heap-size_ HEAP
  broker := RpcBroker
  broker.register-procedure PROCEDURE-FILL:: | _ |
    fill-memory --free=free
    [1, 2, "result"]
  broker.register-procedure PROCEDURE-OK:: 42
  broker.install
  own := Process.current.id
  task --background::
    // Releases the memory after a while. This task also handles messages.
    while not ballast: catch: yield
    100.repeat: catch: yield
    ballast = null
  exception := catch: with-timeout --ms=20_000:
    expect-equals 3 (rpc.invoke own PROCEDURE-FILL null).size
  expect (not exception or is-oom exception)
  ballast = null
  expect-equals 42 (rpc.invoke own PROCEDURE-OK null)
  // The idle tasks end.
  sleep --ms=1_200
  expect-equals 42 (rpc.invoke own PROCEDURE-OK null)

is-oom exception -> bool:
  return exception == "OUT_OF_MEMORY"
      or exception == "ALLOCATION_FAILED"
      or exception == "MALLOC_FAILED"
