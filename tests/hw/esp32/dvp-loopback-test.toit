// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can be
// found in the tests/LICENSE file.

import expect show *
import esp32.dvp
import gpio
import gpio.pwm
import i2s
import system

import .test

main:
  run-test: test

is-s3 := system.architecture == system.ARCHITECTURE-ESP32S3
DATA-PINS ::= is-s3
    ? [6, 7, 8, 11, 14, 15, 16, 18]
    : [4, 5, 13, 14, 18, 21, 22, 23]
PCLK-PIN ::= is-s3 ? 39 : 25
VSYNC-PIN ::= is-s3 ? 40 : 26
HREF-PIN ::= is-s3 ? 41 : 33
XCLK-PIN ::= is-s3 ? 48 : 32
I2S-SCK ::= is-s3 ? 39 : 32
I2S-WS ::= is-s3 ? 40 : 2
I2S-TX ::= is-s3 ? 41 : 15

clock-byte data-pins/List pclk/gpio.Pin value/int -> none:
  for bit := 0; bit < 8; bit++:
    (data-pins[bit] as gpio.Pin).set ((value >> bit) & 1)
  pclk.set 0
  pclk.set 1
  pclk.set 0

tick-pclk pclk/gpio.Pin count/int -> none:
  count.repeat:
    pclk.set 0
    pclk.set 1
    pclk.set 0

send-frame
    data-pins/List
    pclk/gpio.Pin
    vsync/gpio.Pin
    href/gpio.Pin
    bytes/ByteArray -> none:
  href.set 0
  vsync.set 1
  tick-pclk pclk 4
  href.set 1
  bytes.do: | b |
    clock-byte data-pins pclk b
  href.set 0
  tick-pclk pclk 8
  sleep --ms=2
  vsync.set 0
  tick-pclk pclk 4

pulse-blanking vsync/gpio.Pin href/gpio.Pin pclk/gpio.Pin -> none:
  href.set 0
  pclk.set 0
  vsync.set 1
  tick-pclk pclk 4
  vsync.set 0
  tick-pclk pclk 4

with-loopback-pins [block]:
  data-pins := List DATA-PINS.size: gpio.Pin DATA-PINS[it] --input --output
  pclk := gpio.Pin PCLK-PIN --input --output
  vsync := gpio.Pin VSYNC-PIN --input --output
  href := gpio.Pin HREF-PIN --input --output
  try:
    pclk.set 0
    vsync.set 0
    href.set 0
    block.call data-pins pclk vsync href
  finally:
    href.close
    vsync.close
    pclk.close
    data-pins.do: it.close

test:
  // Probe whether this firmware image has CONFIG_TOIT_ENABLE_DVP enabled.
  probe := null
  err := catch:
    probe = dvp.Port
        --data=DATA-PINS
        --pclk=PCLK-PIN
        --vsync=VSYNC-PIN
        --href=HREF-PIN
        --buffer-size=64
  if err == "PRIMITIVE_LOOKUP_FAILED" or err == "UNIMPLEMENTED":
    print "DVP skipped: CONFIG_TOIT_ENABLE_DVP is disabled in this firmware."
    return
  if err: throw err
  // Verify integer GPIO reservation conflicts before closing probe.
  expect-throw "ALREADY_IN_USE": gpio.Pin DATA-PINS[0] --input
  expect-throw "ALREADY_IN_USE": gpio.Pin PCLK-PIN --input
  probe.close

  // Verify pins were released cleanly.
  check-pin := gpio.Pin DATA-PINS[0] --input
  check-pin.close

  // Verify I2S0 arbitration on classic ESP32.
  if not is-s3:
    test-i2s0-arbitration

  // Verify raw capture, byte-swap, stride=2, nested lease guard, and neutering.
  test-raw-loopback
  test-stride2-and-swap

  // Verify variable-length JPEG capture, corrupt drop, and grab-latest ring policy.
  test-jpeg-loopback

  // Verify PWM XCLK coexistence (20 MHz).
  test-pwm-coexistence

test-i2s0-arbitration -> none:
  bus1 := i2s.Bus --master=true --tx=I2S-TX --sck=I2S-SCK --ws=I2S-WS
  try:
    // I2S0 is occupied by bus1, so DVP must fail with ALREADY_IN_USE.
    expect-throw "ALREADY_IN_USE":
      dvp.Port
          --data=DATA-PINS
          --pclk=PCLK-PIN
          --vsync=VSYNC-PIN
          --href=HREF-PIN
          --buffer-size=64
  finally:
    bus1.close

  // Opening DVP reserves I2S0; a second I2S bus cannot acquire a slot while
  // I2S0 is held by DVP and I2S1 is held by bus-a.
  port := dvp.Port
      --data=DATA-PINS
      --pclk=PCLK-PIN
      --vsync=VSYNC-PIN
      --href=HREF-PIN
      --buffer-size=64
  try:
    bus-a := i2s.Bus --master=true --tx=I2S-TX --sck=I2S-SCK --ws=I2S-WS
    try:
      expect-throw "ALREADY_IN_USE":
        i2s.Bus --master=true --tx=0 --sck=12 --ws=19
    finally:
      bus-a.close
  finally:
    port.close

test-raw-loopback -> none:
  with-loopback-pins: | data-pins pclk vsync href |
    port := dvp.Port.with-encoded-pins_
        --data=data-pins
        --pclk=pclk
        --vsync=vsync
        --href=href
        --buffer-size=64
        --buffer-count=2
        --jpeg=false
        --grab-latest=true
    try:
      port.start
      sleep --ms=5
      pulse-blanking vsync href pclk
      sleep --ms=5

      expected := ByteArray 64: (it * 3 + 7) & 0xff
      send-frame data-pins pclk vsync href expected

      leaked/ByteArray? := null
      leaked-slice/ByteArray? := null
      with-timeout --ms=2000:
        port.read-frame: | bytes timestamp-us |
          expect-equals 64 bytes.size
          expect timestamp-us > 0
          expect-equals expected bytes
          expect-throw "INVALID_STATE":
            port.read-frame: null
          leaked = bytes
          leaked-slice = bytes[4..12]

      // Leased view and slice must be neutered outside the block.
      expect-equals 0 leaked.size
      expect-throw "OUT_OF_BOUNDS": leaked[0]
      expect-throw "OUT_OF_BOUNDS": leaked-slice[0]
      dst := ByteArray 8
      expect-throw "OUT_OF_BOUNDS": dst.replace 0 leaked-slice

      // Calling close inside read-frame must still neuter before freeing DMA memory.
      leaked2/ByteArray? := null
      send-frame data-pins pclk vsync href expected
      with-timeout --ms=2000:
        port.read-frame: | bytes timestamp-us |
          leaked2 = bytes
          port.close
      expect-equals 0 leaked2.size
    finally:
      port.close

test-stride2-and-swap -> none:
  with-loopback-pins: | data-pins pclk vsync href |
    // 1. Byte-swap with stride 1.
    port := dvp.Port.with-encoded-pins_
        --data=data-pins
        --pclk=pclk
        --vsync=vsync
        --href=href
        --buffer-size=32
        --buffer-count=2
        --jpeg=false
        --byte-swap=true
    try:
      port.start
      sleep --ms=5
      pulse-blanking vsync href pclk
      sleep --ms=5

      input := ByteArray 32: it & 0xff
      send-frame data-pins pclk vsync href input
      with-timeout --ms=2000:
        port.read-frame: | bytes timestamp-us |
          expect-equals 32 bytes.size
          for i := 0; i < 32; i += 2:
            expect-equals input[i + 1] bytes[i]
            expect-equals input[i] bytes[i + 1]
    finally:
      port.close

    // 2. Byte-stride 2 (extract even Y bytes from YUYV-like pairs).
    stride-port := dvp.Port.with-encoded-pins_
        --data=data-pins
        --pclk=pclk
        --vsync=vsync
        --href=href
        --buffer-size=16
        --buffer-count=2
        --jpeg=false
        --byte-stride=2
    try:
      stride-port.start
      sleep --ms=5
      pulse-blanking vsync href pclk
      sleep --ms=5

      bus-bytes := ByteArray 32: (it % 2 == 0) ? (0x20 + it / 2) : 0x80
      send-frame data-pins pclk vsync href bus-bytes
      with-timeout --ms=2000:
        stride-port.read-frame: | bytes timestamp-us |
          expect-equals 16 bytes.size
          for i := 0; i < 16; i++:
            expect-equals (0x20 + i) bytes[i]
    finally:
      stride-port.close

test-jpeg-loopback -> none:
  with-loopback-pins: | data-pins pclk vsync href |
    port := dvp.Port.with-encoded-pins_
        --data=data-pins
        --pclk=pclk
        --vsync=vsync
        --href=href
        --buffer-size=256
        --buffer-count=3
        --jpeg=true
        --grab-latest=true
    try:
      port.start
      sleep --ms=5
      pulse-blanking vsync href pclk
      sleep --ms=5

      // Send a corrupt frame first (missing JPEG SOI 0xFF 0xD8).
      corrupt := ByteArray 24: it + 1
      send-frame data-pins pclk vsync href corrupt
      sleep --ms=10

      // Send 3 valid variable-length JPEG frames into a 3-slot ring with grab-latest=true
      // (1 slot holds the next incoming capture, leaving f2 and f3 queued while f1 is dropped).
      make-jpeg := : | tag/int body-len/int |
        frame := ByteArray body-len
        frame[0] = 0xff
        frame[1] = 0xd8
        for i := 2; i < body-len - 2; i++: frame[i] = tag
        frame[body-len - 2] = 0xff
        frame[body-len - 1] = 0xd9
        frame

      f1 := make-jpeg.call 0x11 20
      f2 := make-jpeg.call 0x22 24
      f3 := make-jpeg.call 0x33 28

      send-frame data-pins pclk vsync href f1
      sleep --ms=5
      send-frame data-pins pclk vsync href f2
      sleep --ms=5
      send-frame data-pins pclk vsync href f3
      sleep --ms=20

      expect port.dropped-frames >= 2
      read-tags := []
      with-timeout --ms=2000:
        for i := 0; i < 2; i++:
          port.read-frame: | bytes timestamp-us |
            expect bytes.size >= 20
            expect-equals 0xff bytes[0]
            expect-equals 0xd8 bytes[1]
            expect-equals 0xff bytes[bytes.size - 2]
            expect-equals 0xd9 bytes[bytes.size - 1]
            read-tags.add bytes[2]
      expect-equals 2 read-tags.size
      expect (read-tags[0] == 0x22 and read-tags[1] == 0x33)
    finally:
      port.close

test-pwm-coexistence -> none:
  generator := pwm.Pwm --frequency=20_000_000
  xclk := generator.start XCLK-PIN --duty-factor=0.5
  try:
    expect generator.frequency >= 10_000_000
    with-loopback-pins: | data-pins pclk vsync href |
      port := dvp.Port.with-encoded-pins_
          --data=data-pins
          --pclk=pclk
          --vsync=vsync
          --href=href
          --buffer-size=32
          --buffer-count=1
          --jpeg=false
      try:
        port.start
        sleep --ms=5
        pulse-blanking vsync href pclk
        sleep --ms=5
        frame := ByteArray 32: (it ^ 0x55) & 0xff
        send-frame data-pins pclk vsync href frame
        with-timeout --ms=2000:
          port.read-frame: | bytes timestamp-us |
            expect-equals frame bytes
      finally:
        port.close
  finally:
    xclk.close
    generator.close
