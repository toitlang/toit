// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *

/**
Checks the encoded errors of all sizes around the one up to which an error is
  encoded only once.
*/

main:
  test-messages
  test-stack-overflow

/** Errors that are encoded by a primitive. */
test-messages:
  smallest := int.MAX
  largest := 0
  for depth := 0; depth < 40; depth += 10:
    last-size/int? := null
    // Longer messages are cut in the trace.
    256.repeat: | n/int |
      trace := trace-of: throw-in-depth depth ("x" * n)
      // The size grows by one byte for each character, and sometimes by more for
      // the length of the message.
      if last-size: expect 1 <= trace.size - last-size <= 4
      last-size = trace.size
      // The byte in front of the message can be an 'x', too.
      if n > 0: expect n <= (longest-run trace) <= n + 1
      smallest = min smallest trace.size
      largest = max largest trace.size
  // Otherwise this test doesn't check both cases.
  expect smallest < 768 < largest

throw-in-depth depth/int message/string -> none:
  if depth == 0: throw message
  throw-in-depth depth - 1 message

/** An error that is encoded by the interpreter. */
test-stack-overflow:
  trace := trace-of: overflow 0
  expect (contains trace "STACK_OVERFLOW".to-byte-array)

overflow depth/int -> int:
  return 1 + (overflow depth + 1)

trace-of [block] -> ByteArray:
  try:
    block.call
  finally: | is-exception exception |
    expect is-exception
    // The 'return' stops the unwinding.
    return exception.trace
  unreachable

longest-run trace/ByteArray -> int:
  result := 0
  run := 0
  trace.do: | byte/int |
    run = byte == 'x' ? run + 1 : 0
    result = max result run
  return result

contains trace/ByteArray needle/ByteArray -> bool:
  if needle.size > trace.size: return false
  (trace.size - needle.size + 1).repeat:
    if trace[it .. it + needle.size] == needle: return true
  return false
