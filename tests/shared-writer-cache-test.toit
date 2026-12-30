// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import io
import monitor
import serial

/**
Tests that tasks can share a device or a writer.

The bytes of a write must not change while the write waits for the bus or for
  room in a buffer.
*/

main:
  test-registers
  test-endian-writer
  test-endian-writer-after-failure

/** A device that waits for its bus before it looks at the bytes, as I2C and SPI devices do. */
class TestRegisters extends serial.Registers:
  bus/monitor.Mutex ::= monitor.Mutex
  written/List ::= []

  constructor: super --byte-size=1

  read-bytes register/int count/int -> ByteArray: unreachable

  write-bytes register/int bytes/ByteArray -> none: unreachable

  write-bytes_ bytes/ByteArray -> none:
    bus.do: written.add bytes.copy

test-registers:
  registers := TestRegisters
  release := monitor.Latch
  tasks := [
    :: registers.write-u8 0x01 0x11,
    :: registers.write-i8 0x02 -2,
    :: registers.write-u16-be 0x03 0x1234,
    :: registers.write-u16-le 0x04 0x1234,
    :: registers.write-i16-be 0x05 -2,
    :: registers.write-i16-le 0x06 -2,
    :: registers.write-u24-be 0x07 0x123456,
    :: registers.write-u24-le 0x08 0x123456,
    :: registers.write-i24-be 0x09 -2,
    :: registers.write-i24-le 0x0a -2,
    :: registers.write-u32-le 0x0c 0x12345678,
    :: registers.write-i32-be 0x0d -2,
    :: registers.write-32-le 0x0e -2,
  ]
  registers.bus.do:
    done := monitor.Semaphore
    tasks.do: | lambda/Lambda |
      task::
        lambda.call
        done.up
    // Let all tasks run until they wait for the bus.
    10.repeat: yield
    release.set done
  tasks.size.repeat: release.get.down

  expect-equals tasks.size registers.written.size
  written := {:}
  registers.written.do: | bytes/ByteArray | written[bytes[0]] = bytes[1..].copy
  expect-bytes-equal #[0x11] written[0x01]
  expect-bytes-equal #[0xfe] written[0x02]
  expect-bytes-equal #[0x12, 0x34] written[0x03]
  expect-bytes-equal #[0x34, 0x12] written[0x04]
  expect-bytes-equal #[0xff, 0xfe] written[0x05]
  expect-bytes-equal #[0xfe, 0xff] written[0x06]
  expect-bytes-equal #[0x12, 0x34, 0x56] written[0x07]
  expect-bytes-equal #[0x56, 0x34, 0x12] written[0x08]
  expect-bytes-equal #[0xff, 0xff, 0xfe] written[0x09]
  expect-bytes-equal #[0xfe, 0xff, 0xff] written[0x0a]
  expect-bytes-equal #[0x78, 0x56, 0x34, 0x12] written[0x0c]
  expect-bytes-equal #[0xff, 0xff, 0xff, 0xfe] written[0x0d]
  expect-bytes-equal #[0xfe, 0xff, 0xff, 0xff] written[0x0e]

/** A writer that has no room until $room is set, like a UART with a full buffer. */
class TestWriter extends io.Writer:
  room/monitor.Latch ::= monitor.Latch
  failure/string? := null
  written/List ::= []

  try-write_ data/io.Data from/int to/int -> int:
    if failure: throw failure
    if not room.has-value:
      room.get
      return 0
    bytes := ByteArray to - from
    data.write-to-byte-array bytes --at=0 from to
    written.add bytes
    return bytes.size

test-endian-writer:
  writer := TestWriter
  done := monitor.Semaphore
  4.repeat: | i/int |
    task::
      writer.big-endian.write-uint32 0x01010101 * (i + 1)
      done.up
  10.repeat: yield
  writer.room.set true
  4.repeat: done.down
  expect-equals 4 writer.written.size
  values := {}
  writer.written.do: | bytes/ByteArray | values.add bytes[0]
  4.repeat: expect (values.contains it + 1)

test-endian-writer-after-failure:
  writer := TestWriter
  writer.room.set true
  writer.failure = "BROKEN"
  expect-throw "BROKEN": writer.little-endian.write-int16 1
  writer.failure = null
  writer.little-endian.write-int16 0x1234
  expect-bytes-equal #[0x34, 0x12] writer.written[0]
