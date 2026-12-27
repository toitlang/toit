// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import gpio
import io
import monitor
import spi
import system
import uart

import .test
import .variants

RX1 ::= Variant.CURRENT.board-connection-pin1
TX1 ::= Variant.CURRENT.board-connection-pin2
RX2 ::= Variant.CURRENT.board-connection-pin2
TX2 ::= Variant.CURRENT.board-connection-pin1

CS ::= Variant.CURRENT.board-connection-pin3
SCLK ::= Variant.CURRENT.board-connection-pin4
MOSI ::= Variant.CURRENT.board-connection-pin5
MISO ::= Variant.CURRENT.board-connection-pin6

PREPARE ::= 0x31
ABORT-IDLE ::= 0x32
ABORT-ACTIVE ::= 0x33
RESUME ::= 0x34
CLOSE-ACTIVE ::= 0x35
NONBYTE-TERMINATION ::= 0x36
MODE2-SETUP ::= 0x37
SYNC ::= 0xa0
READY ::= 0xa1
DONE ::= 0xa2
ABORTED ::= 0xa3

FLAG-TRANSMIT-LSB-FIRST ::= 1 << 0
FLAG-RECEIVE-LSB-FIRST ::= 1 << 1
FLAG-USE-MOSI ::= 1 << 2
FLAG-USE-MISO ::= 1 << 3

class Case:
  name/string
  frequency/int
  mode/int
  transmit/ByteArray
  controller-data/ByteArray
  receive-size/int
  max-transfer-size/int
  fill-byte/int
  dma/bool
  transmit-lsb-first/bool
  receive-lsb-first/bool
  use-mosi/bool
  use-miso/bool

  constructor
      .name
      --.frequency
      --.mode=0
      --.transmit
      --.controller-data
      --.receive-size=controller-data.size
      --.max-transfer-size=(transmit.size > controller-data.size
          ? transmit.size
          : controller-data.size)
      --.fill-byte=0xff
      --.dma=true
      --.transmit-lsb-first=false
      --.receive-lsb-first=false
      --.use-mosi=true
      --.use-miso=true:

main-board1:
  run-test: test-board1

test-board1:
  port := uart.Port --rx=RX1 --tx=TX1 --baud-rate=115200
  expect-equals SYNC port.in.read-byte
  is-classic-esp32 := system.architecture == system.ARCHITECTURE-ESP32
  if not is-classic-esp32: test-mode2-setup port
  bus := spi.Bus --clock=SCLK --mosi=MOSI --miso=MISO

  4.repeat: | mode/int |
    test-case port bus (Case "mode-$(mode)-full-duplex-no-dma"
        --frequency=400_000
        --mode=mode
        --transmit=(pattern 16 (0x40 + mode))
        --controller-data=(pattern 16 (0x10 + mode))
        --max-transfer-size=64
        --dma=false)
    if not is-classic-esp32:
      [1, 3, 16].do: | size/int |
        test-case port bus (Case "mode-$(mode)-full-duplex-dma-$size"
            --frequency=400_000
            --mode=mode
            --transmit=(pattern size 7)
            --controller-data=(pattern size 23)
            --max-transfer-size=size)
    [false, true].do: | dma/bool |
      suffix := dma ? "dma" : "no-dma"
      if not dma or (mode & 1) == 0:
        test-case port bus (Case "mode-$(mode)-receive-$suffix"
            --frequency=400_000
            --mode=mode
            --transmit=#[ ]
            --controller-data=(pattern 16 (0x10 + mode))
            --max-transfer-size=(dma ? 16 : 64)
            --dma=dma
            --use-miso=false)
      test-case port bus (Case "mode-$(mode)-transmit-$suffix"
          --frequency=400_000
          --mode=mode
          --transmit=(pattern 16 (0x40 + mode))
          --controller-data=(pattern 16 (0x10 + mode))
          --receive-size=0
          --max-transfer-size=(dma ? 16 : 64)
          --dma=dma
          --use-mosi=false)

  [50_000, 100_000, 400_000, 1_000_000, 2_000_000].do: | frequency/int |
    if is-classic-esp32:
      test-case port bus (Case "frequency-$(frequency)-receive"
          --frequency=frequency
          --transmit=#[ ]
          --controller-data=(pattern 32 0x15)
          --max-transfer-size=64
          --dma=false
          --use-miso=false)
      test-case port bus (Case "frequency-$(frequency)-transmit"
          --frequency=frequency
          --transmit=(pattern 32 0x51)
          --controller-data=(pattern 32 0x15)
          --receive-size=0
          --max-transfer-size=64
          --dma=false
          --use-mosi=false)
    else:
      test-case port bus (Case "frequency-$frequency"
          --frequency=frequency
          --transmit=(pattern 32 0x51)
          --controller-data=(pattern 32 0x15)
          --max-transfer-size=64
          --dma=false)

  test-case port bus (Case "transmit-lsb-first"
      --frequency=1_000_000
      --transmit=#[0x01, 0x96, 0xe3, 0x55]
      --controller-data=#[0x12, 0x34, 0x56, 0x78]
      --receive-size=0
      --max-transfer-size=64
      --dma=false
      --use-mosi=false
      --transmit-lsb-first)
  test-case port bus (Case "receive-lsb-first"
      --frequency=1_000_000
      --transmit=#[ ]
      --controller-data=#[0x12, 0x34, 0x56, 0x78]
      --max-transfer-size=64
      --dma=false
      --use-miso=false
      --receive-lsb-first)
  test-case port bus (Case "both-lsb-first"
      --frequency=1_000_000
      --transmit=#[0x01, 0x96, 0xe3, 0x55]
      --controller-data=#[0x12, 0x34, 0x56, 0x78]
      --max-transfer-size=64
      --dma=false
      --transmit-lsb-first
      --receive-lsb-first)

  [1, 3, 4, 17, 64].do: | size/int |
    test-case port bus (Case "non-dma-$size"
        --frequency=1_000_000
        --transmit=(pattern size 0x62)
        --controller-data=(pattern size 0x26)
        --max-transfer-size=64
        --dma=false)

  [1, 3, 4, 17, 257, 4_092].do: | size/int |
    frequency := size > 1_000 ? 5_000_000 : 1_000_000
    if is-classic-esp32:
      test-case port bus (Case "dma-receive-$size"
          --frequency=frequency
          --transmit=#[ ]
          --controller-data=(pattern size 0x37)
          --max-transfer-size=4_092
          --use-miso=false)
      test-case port bus (Case "dma-transmit-$size"
          --frequency=frequency
          --transmit=(pattern size 0x73)
          --controller-data=(pattern size 0x37)
          --receive-size=0
          --max-transfer-size=4_092
          --use-mosi=false)
    else:
      test-case port bus (Case "dma-$size"
          --frequency=frequency
          --transmit=(pattern size 0x73)
          --controller-data=(pattern size 0x37)
          --max-transfer-size=4_092)

  // Use exact capacities across DMA descriptor boundaries. Extra capacity
  // in the test would hide a missing final word in a full receive buffer.
  [4_088, 4_092, 4_096, 4_100, 4_104, 8_192].do: | size/int |
    [0, 2].do: | mode/int |
      [23, 91].do: | seed/int |
        test-case port bus (Case "dma-boundary-$(size)-$(mode)-$seed"
            --frequency=125_000
            --mode=mode
            --transmit=#[ ]
            --controller-data=(pattern size seed)
            --receive-size=size
            --max-transfer-size=size
            --use-miso=false)

  test-case port bus (Case "fill"
      --frequency=1_000_000
      --transmit=#[1, 2, 3]
      --controller-data=(pattern 12 0x48)
      --receive-size=12
      --max-transfer-size=64
      --dma=false
      --fill-byte=0xa5)

  test-case port bus (Case "controller-ends-early"
      --frequency=1_000_000
      --transmit=(pattern 32 0x84)
      --controller-data=(pattern 7 0x49)
      --receive-size=32
      --max-transfer-size=64
      --dma=false)

  test-case port bus (Case "target-transmit-only"
      --frequency=1_000_000
      --transmit=(pattern 19 0x95)
      --controller-data=(pattern 19 0x59)
      --receive-size=0
      --max-transfer-size=19
      --use-mosi=false)

  test-case port bus (Case "target-receive-only"
      --frequency=1_000_000
      --transmit=#[ ]
      --controller-data=(pattern 19 0x6a)
      --receive-size=19
      --max-transfer-size=19
      --use-miso=false)

  3.repeat:
    [false, true].do: | dma/bool |
      test-abort port bus ABORT-IDLE dma
      test-abort port bus ABORT-ACTIVE dma
      test-close-active port bus dma

  // Exercise the controller bus's device ownership and bounded native slots.
  // The devices deliberately omit CS because no transfers are performed.
  devices := List 6:
    bus.device --frequency=100_000
  expect-throws "ALREADY_IN_USE":
    bus.device --frequency=100_000
  devices[2].close
  replacement := bus.device --frequency=100_000
  bus.close
  devices.do: | device/spi.Device |
    expect-throws "CLOSED": device.write #[0]
  expect-throws "CLOSED": replacement.write #[0]

  // ESP-IDF's SPI controller API can only issue whole bytes. Drive mode-0
  // clocks directly to verify target completion and reuse when CS rises in
  // the middle of a byte.
  test-nonbyte-termination port

  if is-classic-esp32:
    [1, 3].do: | mode/int |
      expect-throws "INVALID_ARGUMENT":
        spi.Target
            --mosi=MOSI
            --clock=SCLK
            --cs=CS
            --mode=mode
            --dma=true
    expect-throws "INVALID_ARGUMENT":
      spi.Target
          --mosi=MOSI
          --miso=MISO
          --clock=SCLK
          --cs=CS
          --mode=0
          --dma=true
  port.close

/**
Runs a single test case.

The caller creates the cases one at a time. The buffers of all of them together need
  almost 130 KB, which is too much for an ESP32.
*/
test-case port/uart.Port bus/spi.Bus current/Case -> none:
  print "SPI target: $(current.name)"
  device := bus.device
      --cs=CS
      --frequency=current.frequency
      --mode=current.mode
      --cs-setup-cycles=1
  // Keep CS at its inactive level before the target arms the peripheral.
  // A floating CS can otherwise look like an immediate zero-bit transfer.
  prepare-target port current

  controller-result := current.controller-data.copy
  if controller-result.size <= spi.DEFAULT-TARGET-MAX-TRANSFER-SIZE:
    device.transfer controller-result --read=true
  else:
    // The ESP32 controller driver also defaults to a 4092-byte DMA limit.
    // Keep CS asserted across chunks so the target sees one full transfer.
    device.with-reserved-bus:
      from := 0
      while from < controller-result.size:
        to := min (from + spi.DEFAULT-TARGET-MAX-TRANSFER-SIZE) controller-result.size
        device.transfer controller-result --from=from --to=to --read
            --keep-cs-active=(to < controller-result.size)
        from = to
  device.close

  target-result := read-target-result port
  expected-target := current.controller-data.copy
  if current.receive-lsb-first: reverse-bits-in-place expected-target
  expected-size := current.receive-size < expected-target.size
      ? current.receive-size
      : expected-target.size
  // ESP-IDF documents that classic ESP32 target DMA only commits complete
  // words and discards a controller transaction's trailing bytes.
  is-classic-esp32 := system.architecture == system.ARCHITECTURE-ESP32
  if is-classic-esp32 and current.dma: expected-size &= ~3
  expected-target = expected-target.copy 0 expected-size
  expect-equals expected-target target-result

  if current.use-miso:
    expected-controller := ByteArray current.controller-data.size
    expected-controller.fill current.fill-byte
    copy-size := current.transmit.size < expected-controller.size
        ? current.transmit.size
        : expected-controller.size
    expected-controller.replace 0 (current.transmit.copy 0 copy-size)
    if current.transmit-lsb-first: reverse-bits-in-place expected-controller
    expect-equals expected-controller controller-result

main-board2:
  run-test --background: test-board2

test-board2:
  port := uart.Port --rx=RX2 --tx=TX2 --baud-rate=115200
  port.out.write #[SYNC] --flush
  while true:
    command := port.in.read-byte
    if command == ABORT-IDLE or command == ABORT-ACTIVE:
      test-abort-target port command
      continue
    if command == CLOSE-ACTIVE:
      test-close-active-target port
      continue
    if command == NONBYTE-TERMINATION:
      test-nonbyte-target port
      continue
    if command == MODE2-SETUP:
      test-mode2-setup-target port
      continue
    if command != PREPARE: throw "Unknown command: $command"

    mode := port.in.read-byte
    flags := port.in.read-byte
    dma := port.in.read-byte != 0
    fill-byte := port.in.read-byte
    max-transfer-size := port.in.little-endian.read-uint32
    receive-size := port.in.little-endian.read-uint32
    transmit-size := port.in.little-endian.read-uint32
    transmit := port.in.read-bytes transmit-size

    target := spi.Target
        --mosi=((flags & FLAG-USE-MOSI) != 0 ? MOSI : null)
        --miso=((flags & FLAG-USE-MISO) != 0 ? MISO : null)
        --clock=SCLK
        --cs=CS
        --mode=mode
        --transmit-lsb-first=((flags & FLAG-TRANSMIT-LSB-FIRST) != 0)
        --receive-lsb-first=((flags & FLAG-RECEIVE-LSB-FIRST) != 0)
        --max-transfer-size=max-transfer-size
        --dma=dma

    result := target.transfer transmit
        --receive-size=receive-size
        --fill-byte=fill-byte
        --when-armed=:
          port.out.write #[READY] --flush

    port.out.write #[DONE] --flush
    port.out.little-endian.write-uint32 result.size
    port.out.write result --flush
    target.close

test-abort port/uart.Port bus/spi.Bus command/int dma/bool -> none:
  active := command == ABORT-ACTIVE
  kind := active ? "active" : "idle"
  suffix := dma ? "dma" : "no-dma"
  print "SPI target: abort-$kind-$suffix"

  device := bus.device
      --cs=CS
      --frequency=(dma ? 400_000 : 100_000)
      --mode=0
      --cs-setup-cycles=1
  port.out.write #[command, dma ? 1 : 0] --flush
  expect-equals READY port.in.read-byte

  if active:
    // Leave CS asserted after a partial transaction. The target must abort
    // without waiting for the controller to deassert it.
    device.with-reserved-bus:
      device.transfer #[0x5a] --keep-cs-active
      expect-equals ABORTED port.in.read-byte
      // End the controller-side transaction while the target CS input is
      // disconnected. Board 2 does not re-arm until RESUME is sent below.
      device.transfer #[0]
  else:
    expect-equals ABORTED port.in.read-byte

  port.out.write #[RESUME] --flush
  expect-equals READY port.in.read-byte
  2.repeat: | index |
    expected := pattern 8 ((active ? 0xb4 : 0x4b) + index)
    controller-data := expected.copy
    device.transfer controller-data
    received := read-target-result port
    expect-equals expected received
    if index == 0:
      port.out.write #[RESUME] --flush
      expect-equals READY port.in.read-byte
  device.close

test-abort-target port/uart.Port command/int -> none:
  dma := port.in.read-byte != 0
  target := spi.Target
      --mosi=MOSI
      --clock=SCLK
      --cs=CS
      --max-transfer-size=64
      --dma=dma

  timeout-ms := command == ABORT-ACTIVE ? 200 : 20
  expect-throws DEADLINE-EXCEEDED-ERROR:
    with-timeout --ms=timeout-ms:
      target.transfer #[ ]
          --receive-size=64
          --when-armed=:
            port.out.write #[READY] --flush

  port.out.write #[ABORTED] --flush
  expect-equals RESUME port.in.read-byte

  2.repeat: | index |
    result := target.transfer #[ ]
        --receive-size=8
        --when-armed=:
          port.out.write #[READY] --flush
    port.out.write #[DONE] --flush
    port.out.little-endian.write-uint32 result.size
    port.out.write result --flush
    if index == 0: expect-equals RESUME port.in.read-byte
  target.close

test-close-active port/uart.Port bus/spi.Bus dma/bool -> none:
  suffix := dma ? "dma" : "no-dma"
  print "SPI target: close-active-$suffix"

  device := bus.device
      --cs=CS
      --frequency=400_000
      --mode=0
      --cs-setup-cycles=1
  port.out.write #[CLOSE-ACTIVE, dma ? 1 : 0] --flush
  expect-equals READY port.in.read-byte
  expect-equals ABORTED port.in.read-byte

  port.out.write #[RESUME] --flush
  expect-equals READY port.in.read-byte
  expected := pattern 8 0x6d
  controller-data := expected.copy
  device.transfer controller-data
  expect-equals expected (read-target-result port)
  device.close

test-close-active-target port/uart.Port -> none:
  dma := port.in.read-byte != 0
  target := spi.Target
      --mosi=MOSI
      --clock=SCLK
      --cs=CS
      --max-transfer-size=64
      --dma=dma

  armed := monitor.Latch
  done := monitor.Latch
  transfer-error := null
  task::
    transfer-error = catch:
      target.transfer #[ ]
          --receive-size=8
          --when-armed=:
            expect-throw "INVALID_STATE": target.close
            expect-throw "INVALID_STATE": target.transfer #[0]
            armed.set true
            port.out.write #[READY] --flush
    done.set true
  armed.get
  target.close
  done.get
  expect-equals "CLOSED" transfer-error
  port.out.write #[ABORTED] --flush

  expect-equals RESUME port.in.read-byte
  target = spi.Target
      --mosi=MOSI
      --clock=SCLK
      --cs=CS
      --max-transfer-size=64
      --dma=dma
  result := target.transfer #[ ]
      --receive-size=8
      --when-armed=:
        port.out.write #[READY] --flush
  port.out.write #[DONE] --flush
  port.out.little-endian.write-uint32 result.size
  port.out.write result --flush
  target.close

test-mode2-setup port/uart.Port -> none:
  print "SPI target: mode-2 DMA data setup before falling edge"
  cs := gpio.Pin CS --output --value=1
  clock := gpio.Pin SCLK --output --value=1
  mosi := gpio.Pin MOSI --output --value=0
  miso := gpio.Pin MISO --input
  expected := #[0x07, 0x55, 0xa5, 0xe1]
  outgoing := #[0x17, 0x36, 0x55, 0x74]
  received := ByteArray expected.size
  try:
    port.out.write #[MODE2-SETUP] --flush
    expect-equals READY port.in.read-byte
    cs.set 0
    sleep --ms=1
    (expected.size * 8).repeat: | index/int |
      byte := index / 8
      bit := 7 - index % 8
      mosi.set ((outgoing[byte] >> bit) & 1)
      sleep --ms=1
      // CPHA=0 requires the data to be stable before the leading edge.
      // Sampling well before it avoids depending on controller input delay.
      received[byte] = (received[byte] << 1) | miso.get
      clock.set 0
      sleep --ms=1
      clock.set 1
      sleep --ms=1
    cs.set 1
    expect-equals outgoing (read-target-result port)
    expect-equals expected received
  finally:
    miso.close
    mosi.close
    clock.close
    cs.close

test-mode2-setup-target port/uart.Port -> none:
  target := spi.Target
      --mosi=MOSI
      --miso=MISO
      --clock=SCLK
      --cs=CS
      --mode=2
      --max-transfer-size=4
  try:
    result := target.transfer #[0x07, 0x55, 0xa5, 0xe1]
        --when-armed=:
          port.out.write #[READY] --flush
    port.out.write #[DONE] --flush
    port.out.little-endian.write-uint32 result.size
    port.out.write result --flush
  finally:
    target.close

test-nonbyte-termination port/uart.Port -> none:
  print "SPI target: non-byte-aligned CS termination"
  cs := gpio.Pin CS --output --value=1
  clock := gpio.Pin SCLK --output --value=0
  mosi := gpio.Pin MOSI --output --value=0
  try:
    // Avoid counts congruent to one modulo eight. ESP32-S3's hardware exposes
    // an N-1 counter for early termination, making those cases byte-ambiguous
    // (one clock is indistinguishable from no clocks at all).
    [2, 7, 10, 15, 31].do: | bit-count/int |
      port.out.write #[NONBYTE-TERMINATION, bit-count] --flush
      expect-equals READY port.in.read-byte
      bitbang-mode0 cs clock mosi bit-count
      expect-equals (bit-count + 7) / 8 (read-target-result port).size

      // Reuse the same target immediately for a complete two-byte exchange.
      port.out.write #[RESUME] --flush
      expect-equals READY port.in.read-byte
      bitbang-mode0 cs clock mosi 16
      expect-equals 2 (read-target-result port).size
  finally:
    mosi.close
    clock.close
    cs.close

test-nonbyte-target port/uart.Port -> none:
  bit-count := port.in.read-byte
  target := spi.Target
      --mosi=MOSI
      --clock=SCLK
      --cs=CS
      --max-transfer-size=8
      --dma=false

  result := target.transfer #[ ]
      --receive-size=8
      --when-armed=:
        port.out.write #[READY] --flush
  port.out.write #[DONE] --flush
  port.out.little-endian.write-uint32 result.size
  port.out.write result --flush
  expect-equals (bit-count + 7) / 8 result.size

  expect-equals RESUME port.in.read-byte
  result = target.transfer #[ ]
      --receive-size=8
      --when-armed=:
        port.out.write #[READY] --flush
  port.out.write #[DONE] --flush
  port.out.little-endian.write-uint32 result.size
  port.out.write result --flush
  expect-equals 2 result.size
  target.close

bitbang-mode0 cs/gpio.Pin clock/gpio.Pin mosi/gpio.Pin bit-count/int -> none:
  cs.set 0
  sleep --ms=1
  bit-count.repeat: | index/int |
    mosi.set (index & 1)
    sleep --ms=1
    clock.set 1
    sleep --ms=1
    clock.set 0
    sleep --ms=1
  sleep --ms=1
  cs.set 1

prepare-target port/uart.Port current/Case:
  flags := 0
  if current.transmit-lsb-first: flags |= FLAG-TRANSMIT-LSB-FIRST
  if current.receive-lsb-first: flags |= FLAG-RECEIVE-LSB-FIRST
  if current.use-mosi: flags |= FLAG-USE-MOSI
  if current.use-miso: flags |= FLAG-USE-MISO

  port.out.write #[
    PREPARE,
    current.mode,
    flags,
    current.dma ? 1 : 0,
    current.fill-byte,
  ]
  port.out.little-endian.write-uint32 current.max-transfer-size
  port.out.little-endian.write-uint32 current.receive-size
  port.out.little-endian.write-uint32 current.transmit.size
  port.out.write current.transmit --flush
  expect-equals READY port.in.read-byte

read-target-result port/uart.Port -> ByteArray:
  expect-equals DONE port.in.read-byte
  size := port.in.little-endian.read-uint32
  return port.in.read-bytes size

pattern size/int seed/int -> ByteArray:
  result := ByteArray size
  size.repeat: | index/int |
    result[index] = (seed + index * 37) & 0xff
  return result

reverse-bits-in-place bytes/ByteArray -> none:
  bytes.size.repeat: | index/int |
    value := bytes[index]
    value = ((value & 0x55) << 1) | ((value >> 1) & 0x55)
    value = ((value & 0x33) << 2) | ((value >> 2) & 0x33)
    bytes[index] = ((value << 4) | (value >> 4)) & 0xff

expect-throws expected [code]:
  expect-equals expected (catch code)
