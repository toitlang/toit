// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import io
import spi

/**
A fake SPI device with register addresses of $register-size bytes.

The most significant bit of the first byte is 1 for reads and 0 for writes.
*/
class FakeDevice extends spi.DeviceBase_:
  register-size/int
  byte-order/io.ByteOrder
  memory ::= ByteArray 256

  constructor --.register-size --.byte-order=io.BIG-ENDIAN:

  transfer data/ByteArray --from/int=0 --to/int=data.size --read/bool=false
      --dc/int=0 --command/int=0 --address/int=0 --keep-cs-active/bool=false -> none:
    is-read := data[from] & 0x80 != 0
    expect-equals read is-read
    register := byte-order.read-uint data register-size from
    register &= (1 << (register-size * 8 - 1)) - 1
    (to - from - register-size).repeat:
      if is-read: data[from + register-size + it] = memory[register + it]
      else: memory[register + it] = data[from + register-size + it]
    // A device doesn't send anything useful while it receives the address.
    if is-read: register-size.repeat: data[from + it] = 0xee

  with-reserved-bus [block]: block.call

  close:

main:
  [1, 2, 3].do: | size/int |
    device := FakeDevice --register-size=size
    test device (device.registers --byte-size=size)

  // The deprecated constructor uses registers of one byte.
  device := FakeDevice --register-size=1
  test device (spi.Registers device)

test device/FakeDevice registers/spi.Registers:
  registers.write-bytes 0x10 #[1, 2, 3, 4]
  expect-bytes-equal #[1, 2, 3, 4] (device.memory.copy 0x10 0x14)
  expect-bytes-equal #[1, 2, 3, 4] (registers.read-bytes 0x10 4)
  expect-equals 1 (registers.read-u8 0x10)
  expect-equals 0x0102 (registers.read-u16-be 0x10)

  registers.write-u8 0x20 0x42
  expect-equals 0x42 device.memory[0x20]
  registers.write-u32-le 0x24 0x12345678
  expect-equals 0x12345678 (registers.read-u32-le 0x24)
