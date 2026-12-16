// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import rpc
import rpc.broker show RpcBroker
import system show process-stats

BUFFER-COUNT ::= 16
PROCEDURE-ECHO ::= 500

main:
  broker := RpcBroker
  broker.install
  broker.register-procedure PROCEDURE-ECHO:: it

  [512, 1024].do: | size/int |
    test-collection size
    test-nested-view size
    test-rpc size

test-collection size/int -> none:
  buffers := List BUFFER-COUNT: new-buffer size --seed=it
  2.repeat: | round |
    // Drop alternate buffers and reverse the parity in the second round.
    buffers.size.repeat: | index |
      if index % 2 == round: buffers[index] = null
    2.repeat: process-stats --gc

    buffers.size.repeat: | index |
      bytes := buffers[index]
      if bytes:
        expect-pattern bytes size --seed=(round * BUFFER-COUNT + index)
      else:
        bytes = ByteArray.external size
        expect-equals size bytes.size
        bytes.do: expect-equals 0 it
        bytes.fill: pattern it --seed=((round + 1) * BUFFER-COUNT + index)
        buffers[index] = bytes

  process-stats --gc
  buffers.size.repeat: | index |
    generation := 1 + index % 2
    expect-pattern buffers[index] size --seed=(generation * BUFFER-COUNT + index)

test-nested-view size/int -> none:
  buffers := List BUFFER-COUNT: new-buffer size --seed=it
  outer := buffers.last[10..size - 10]
  // Slicing syntax flattens slices, so construct a nested view explicitly.
  inner := ByteArraySlice_ outer 11 (outer.size - 7)
  buffers.fill null
  process-stats --gc
  expect-pattern inner (size - 38) --seed=(BUFFER-COUNT - 1) --offset=21

  inner.replace 0 #[11, 12]
  inner[2] = 13
  expect-bytes-equal #[11, 12, 13] outer[11..14]
  outer[14] = 14
  outer = null
  process-stats --gc
  expect-bytes-equal #[11, 12, 13, 14] inner[0..4]
  expect-pattern inner[4..] (size - 42) --seed=(BUFFER-COUNT - 1) --offset=25

test-rpc size/int -> none:
  neighbor := new-buffer size --seed=7
  bytes := new-buffer size --seed=42
  view := bytes[10..60]
  reply/List := rpc.invoke Process.current.id PROCEDURE-ECHO [bytes, view, bytes]
  expect bytes.is-empty
  expect-pattern neighbor size --seed=7
  expect-pattern reply[0] size --seed=42
  expect-pattern reply[1] 50 --seed=42 --offset=10
  expect-pattern reply[2] size --seed=42

  // Repeated references must become independently owned on receipt.
  reply[0].fill 0xff
  reply[0] = null
  process-stats --gc
  expect-pattern reply[2] size --seed=42

new-buffer size/int --seed/int -> ByteArray:
  bytes := ByteArray.external size
  bytes.fill: pattern it --seed=seed
  return bytes

expect-pattern bytes/ByteArray size/int --seed/int --offset/int=0 -> none:
  expect-equals size bytes.size
  size.repeat: | index |
    expect-equals (pattern (index + offset) --seed=seed) bytes[index]

pattern index/int --seed/int -> int:
  return (seed * 17 + index * 31 + (index >> 8)) & 0xff
