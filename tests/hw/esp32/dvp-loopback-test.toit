// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can be
// found in the tests/LICENSE file.

import dvp
import expect show *
import gpio
import gpio.pwm
import i2s
import monitor
import system

import .test

main:
  run-test: test

IS-S3 ::= system.architecture == system.ARCHITECTURE-ESP32S3
// On the ESP32 the test must not use GPIO 14, 26, 27, and 32. On board 1 they form
// a voltage divider, and fast signals there can send the chip into a deep sleep
// that it only leaves after a power cycle (see 'variants.toit').
// GPIO 25 and 33, and GPIO 18 and 19/21 are connected with 330 Ohm. Of these, only
// one pin each belongs to the port. The other one gets a signal of its own (XCLK
// and servo), which the resistor keeps from disturbing the port.
DATA-PINS ::= IS-S3
    ? [6, 7, 8, 11, 14, 15, 16, 18]
    : [2, 4, 5, 13, 15, 21, 22, 23]
PCLK-PIN ::= IS-S3 ? 39 : 25
VSYNC-PIN ::= IS-S3 ? 40 : 16
HREF-PIN ::= IS-S3 ? 41 : 17
XCLK-PIN ::= IS-S3 ? 48 : 18
SERVO-PIN ::= IS-S3 ? 5 : 33
I2S-SCK ::= IS-S3 ? 39 : 33
I2S-WS ::= IS-S3 ? 40 : 18
I2S-TX ::= IS-S3 ? 41 : 19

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
  // Classic ESP32 I2S0 camera slave (`SM_0A00_0B00`) pushes each latched byte
  // into its RX FIFO on the following active PCLK edge while HREF is high;
  // under slow software bit-banging (unlike a continuous-PCLK camera sensor's
  // synchronous HREF falling edge), pulse one trailing flush clock before
  // dropping HREF. ESP32-S3 LCD_CAM writes N bytes on N active PCLK edges.
  if not IS-S3:
    tick-pclk pclk 1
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

  // Reject out-of-range pins and restricted flash pins for owned arguments.
  expect-throw "INVALID_ARGUMENT":
    dvp.Port --data=([64] + DATA-PINS[1..]) --pclk=PCLK-PIN --vsync=VSYNC-PIN --href=HREF-PIN --buffer-size=64
  expect-throw "PERMISSION_DENIED":
    dvp.Port
        --data=([IS-S3 ? 26 : 6] + DATA-PINS[1..])
        --pclk=PCLK-PIN
        --vsync=VSYNC-PIN
        --href=HREF-PIN
        --buffer-size=64

  // Verify I2S0 arbitration on classic ESP32.
  if not IS-S3:
    test-i2s0-arbitration

  // Verify raw capture, multi-chunk EOF_CHUNK, prime sizes, overflow reject, concurrent stop, and borrowed VSYNC restore.
  test-raw-loopback
  test-timestamp
  test-multichunk-raw-loopback
  test-prime-and-state-transitions
  test-full-buffers
  test-close-in-canceled-task
  test-packings
  test-configure
  test-configure-while-frame-is-used
  test-configure-without-memory

  // Verify variable-length JPEG capture, corrupt/overflow drop, and grab-latest ring policy.
  test-jpeg-loopback

  // Verify PWM XCLK coexistence (20 MHz + 50 Hz).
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
        i2s.Bus --master=true --tx=0 --sck=12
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

// Programs must be able to compute the age of a frame with `Time.monotonic-us`.
test-timestamp -> none:
  with-loopback-pins: | data-pins pclk vsync href |
    port := dvp.Port.with-encoded-pins_
        --data=data-pins
        --pclk=pclk
        --vsync=vsync
        --href=href
        --buffer-size=64
    try:
      port.start
      sleep --ms=5
      pulse-blanking vsync href pclk
      sleep --ms=5
      send-frame data-pins pclk vsync href (ByteArray 64: it)
      sent-us := Time.monotonic-us
      // The time must be the one of the end of the frame, not the one of reading it.
      sleep --ms=50
      with-timeout --ms=2000:
        port.read-frame: | _ timestamp-us/int |
          // Soon after the boot, other clocks of the ESP32 are only a few
          // milliseconds off. The tolerance must be smaller than that.
          expect sent-us - 2_000 <= timestamp-us <= sent-us + 1_000
    finally:
      port.close

test-multichunk-raw-loopback -> none:
  with-loopback-pins: | data-pins pclk vsync href |
    // 1536 bytes = 3 * 512 EOF_CHUNK boundaries on classic ESP32 I2S0.
    size := 1536
    port := dvp.Port.with-encoded-pins_
        --data=data-pins
        --pclk=pclk
        --vsync=vsync
        --href=href
        --buffer-size=size
        --buffer-count=2
        --jpeg=false
        --grab-latest=true
    try:
      port.start
      sleep --ms=5
      pulse-blanking vsync href pclk
      sleep --ms=5

      expected := ByteArray size: (it * 5 + 13) & 0xff
      send-frame data-pins pclk vsync href expected
      with-timeout --ms=4000:
        port.read-frame: | bytes timestamp-us |
          expect-equals size bytes.size
          expect timestamp-us > 0
          expect-equals expected bytes
      expect-equals 0 port.dropped-frame-count
    finally:
      port.close

test-prime-and-state-transitions -> none:
  with-loopback-pins: | data-pins pclk vsync href |
    // Pulse VSYNC *before* Port creation to ensure no stale/early IRQ state crashes.
    pulse-blanking vsync href pclk
    pulse-blanking vsync href pclk

    port := dvp.Port.with-encoded-pins_
        --data=data-pins
        --pclk=pclk
        --vsync=vsync
        --href=href
        --buffer-size=17
        --buffer-count=2
        --jpeg=false
        --grab-latest=true
    try:
      // Unstarted port must fail immediately rather than hanging.
      expect-throw "INVALID_STATE":
        port.read-frame: null

      port.start
      sleep --ms=5
      pulse-blanking vsync href pclk
      sleep --ms=5

      // Oversized 18-byte frame must be rejected cleanly.
      oversized := ByteArray 18: it & 0xff
      send-frame data-pins pclk vsync href oversized
      sleep --ms=5

      // Exact 17-byte prime frame must arrive cleanly.
      prime := ByteArray 17: (it * 7 + 3) & 0xff
      send-frame data-pins pclk vsync href prime
      with-timeout --ms=2000:
        port.read-frame: | bytes timestamp-us |
          expect-equals prime bytes
      expect port.dropped-frame-count >= 1

      // Stopping while another task is blocked in read-frame must wake with INVALID_STATE.
      reader-err := null
      reader-done := monitor.Latch
      task::
        try:
          reader-err = catch:
            port.read-frame: null
        finally:
          reader-done.set true
      sleep --ms=20
      port.stop
      with-timeout --ms=2000: reader-done.get
      expect-equals "INVALID_STATE" reader-err

      // Stopping and immediately restarting without yielding must still wake a blocked reader.
      port.start
      reader2-err := null
      reader2-done := monitor.Latch
      task::
        try:
          reader2-err = catch:
            port.read-frame: null
        finally:
          reader2-done.set true
      sleep --ms=20
      port.stop
      port.start
      with-timeout --ms=2000: reader2-done.get
      expect-equals "INVALID_STATE" reader2-err
      port.stop

      // Subsequent read-frame while stopped must fail immediately.
      expect-throw "INVALID_STATE":
        port.read-frame: null

      // Rapid start/stop cycles must leave Port state consistent.
      3.repeat:
        port.start
        port.stop
        expect-throw "INVALID_STATE": port.read-frame: null
    finally:
      port.close

    // Verify borrowed VSYNC gpio.Pin ISR handler was restored on close.
    vsync.set 0
    edge-done := monitor.Latch
    task::
      with-timeout --ms=2000:
        vsync.wait-for 1
      edge-done.set true
    sleep --ms=10
    vsync.set 1
    edge-done.get

test-full-buffers -> none:
  with-loopback-pins: | data-pins pclk vsync href |
    port := dvp.Port.with-encoded-pins_
        --data=data-pins
        --pclk=pclk
        --vsync=vsync
        --href=href
        --buffer-size=64
        --buffer-count=2
        --jpeg=false
        --grab-latest=false
    try:
      frames := List 8: | n | ByteArray 64: (it * 3 + n * 17) & 0xff
      expect-next := : | expected/ByteArray |
        with-timeout --ms=2000:
          port.read-frame: | bytes _ | expect-equals expected bytes

      port.start
      sleep --ms=5
      pulse-blanking vsync href pclk
      sleep --ms=5

      // Consecutive frames. None may be lost.
      4.repeat:
        send-frame data-pins pclk vsync href frames[it]
        expect-next.call frames[it]
      expect-equals 0 port.dropped-frame-count

      // The first two frames fill the buffers. The others are dropped.
      4.repeat: send-frame data-pins pclk vsync href frames[it]
      sleep --ms=5
      // The ESP32 already counts the frame that would follow.
      expect-equals (IS-S3 ? 2 : 3) port.dropped-frame-count
      2.repeat: expect-next.call frames[it]

      // Reading the frames made room for new ones.
      pulse-blanking vsync href pclk
      sleep --ms=5
      2.repeat:
        send-frame data-pins pclk vsync href frames[4 + it]
        expect-next.call frames[4 + it]

      // A frame that is much too large doesn't prevent the reception of the next one.
      dropped := port.dropped-frame-count
      send-frame data-pins pclk vsync href (ByteArray 1000: 0x5a)
      sleep --ms=5
      expect port.dropped-frame-count > dropped
      2.repeat:
        send-frame data-pins pclk vsync href frames[6 + it]
        expect-next.call frames[6 + it]
    finally:
      port.close

test-close-in-canceled-task -> none:
  open-port := ::
    dvp.Port
        --data=DATA-PINS
        --pclk=PCLK-PIN
        --vsync=VSYNC-PIN
        --href=HREF-PIN
        --buffer-size=64

  waiting := monitor.Latch
  done := monitor.Latch
  reader := task::
    port/dvp.Port := open-port.call
    try:
      port.start
      waiting.set true
      port.read-frame: null
    finally:
      port.close
      critical-do: done.set true
  with-timeout --ms=2000: waiting.get
  sleep --ms=20
  reader.cancel
  with-timeout --ms=2000: done.get

  // The pins and the peripheral must be free again.
  port/dvp.Port := open-port.call
  port.close

test-packings -> none:
  with-loopback-pins: | data-pins pclk vsync href |
    // 1. Swap the bytes of each pair.
    port := dvp.Port.with-encoded-pins_
        --data=data-pins
        --pclk=pclk
        --vsync=vsync
        --href=href
        --buffer-size=32
        --buffer-count=2
        --jpeg=false
        --packing=dvp.Port.PACKING-SWAP-PAIRS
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

    // 2. Extract the even bytes (Y from YUYV-like pairs).
    even-port := dvp.Port.with-encoded-pins_
        --data=data-pins
        --pclk=pclk
        --vsync=vsync
        --href=href
        --buffer-size=16
        --buffer-count=2
        --jpeg=false
        --packing=dvp.Port.PACKING-EVEN-BYTES
    try:
      even-port.start
      sleep --ms=5
      pulse-blanking vsync href pclk
      sleep --ms=5

      bus-bytes := ByteArray 32: (it % 2 == 0) ? (0x20 + it / 2) : 0x80
      send-frame data-pins pclk vsync href bus-bytes
      with-timeout --ms=2000:
        even-port.read-frame: | bytes timestamp-us |
          expect-equals 16 bytes.size
          for i := 0; i < 16; i++:
            expect-equals (0x20 + i) bytes[i]
    finally:
      even-port.close

    // 3. Extract the odd bytes (Y from UYVY-like pairs).
    odd-port := dvp.Port.with-encoded-pins_
        --data=data-pins
        --pclk=pclk
        --vsync=vsync
        --href=href
        --buffer-size=16
        --buffer-count=2
        --jpeg=false
        --packing=dvp.Port.PACKING-ODD-BYTES
    try:
      odd-port.start
      sleep --ms=5
      pulse-blanking vsync href pclk
      sleep --ms=5

      bus-bytes := ByteArray 32: (it % 2 == 1) ? (0x50 + it / 2) : 0x10
      send-frame data-pins pclk vsync href bus-bytes
      with-timeout --ms=2000:
        odd-port.read-frame: | bytes timestamp-us |
          expect-equals 16 bytes.size
          for i := 0; i < 16; i++:
            expect-equals (0x50 + i) bytes[i]
    finally:
      odd-port.close

// Starts the port, sends one frame, and returns what the port received.
capture-one port/dvp.Port data-pins/List pclk/gpio.Pin vsync/gpio.Pin href/gpio.Pin input/ByteArray -> ByteArray:
  port.start
  expect port.is-started
  sleep --ms=5
  pulse-blanking vsync href pclk
  sleep --ms=5
  send-frame data-pins pclk vsync href input
  result/ByteArray? := null
  with-timeout --ms=4000:
    port.read-frame: | bytes _ | result = bytes.copy
  port.stop
  expect-not port.is-started
  return result

swap-pairs bytes/ByteArray -> ByteArray:
  return ByteArray bytes.size: bytes[it ^ 1]

test-configure -> none:
  with-loopback-pins: | data-pins pclk vsync href |
    port := dvp.Port.with-encoded-pins_
        --data=data-pins
        --pclk=pclk
        --vsync=vsync
        --href=href
        --buffer-size=64
    try:
      capture := : | input/ByteArray | capture-one port data-pins pclk vsync href input

      input := ByteArray 64: (it * 11 + 5) & 0xff
      expect-equals input (capture.call input)

      // Switching to every packing, with new and with reused buffers.
      port.configure --buffer-size=64 --packing=dvp.Port.PACKING-SWAP-PAIRS
      expect-equals (swap-pairs input) (capture.call input)
      port.configure --buffer-size=32 --packing=dvp.Port.PACKING-EVEN-BYTES
      expect-equals (ByteArray 32: input[2 * it]) (capture.call input)
      port.configure --buffer-size=32 --packing=dvp.Port.PACKING-ODD-BYTES
      expect-equals (ByteArray 32: input[2 * it + 1]) (capture.call input)
      port.configure --buffer-size=64 --buffer-count=3
      expect-equals input (capture.call input)

      // A larger frame, and only one buffer.
      large := ByteArray 1536: (it * 7 + 1) & 0xff
      port.configure --buffer-size=large.size --buffer-count=1
      expect-equals large (capture.call large)

      // JPEG and back.
      jpeg := ByteArray 40: 0x55
      jpeg.replace 0 #[0xff, 0xd8]
      jpeg.replace 38 #[0xff, 0xd9]
      port.configure --buffer-size=256 --jpeg
      expect-equals jpeg (capture.call jpeg)
      port.configure --buffer-size=64
      expect-equals input (capture.call input)

      // Invalid arguments don't change the port.
      expect-throw "INVALID_ARGUMENT": port.configure --buffer-size=8
      expect-throw "INVALID_ARGUMENT": port.configure --buffer-size=64 --buffer-count=1 --grab-latest
      expect-throw "INVALID_ARGUMENT":
        port.configure --buffer-size=64 --jpeg --packing=dvp.Port.PACKING-SWAP-PAIRS
      expect-equals input (capture.call input)

      // Only a stopped port can be configured.
      port.start
      expect-throw "INVALID_STATE": port.configure --buffer-size=64
      expect port.is-started
      port.stop

      // The buffers must be freed each time.
      50.repeat: port.configure --buffer-size=(it % 2 == 0 ? 4096 : 1024)
      port.configure --buffer-size=64
      expect-equals input (capture.call input)
    finally:
      port.close
    expect port.is-closed
    expect-not port.is-started
    expect-throw "CLOSED": port.configure --buffer-size=64

test-configure-while-frame-is-used -> none:
  with-loopback-pins: | data-pins pclk vsync href |
    port := dvp.Port.with-encoded-pins_
        --data=data-pins
        --pclk=pclk
        --vsync=vsync
        --href=href
        --buffer-size=64
    try:
      input := ByteArray 64: (it * 11 + 5) & 0xff
      port.start
      sleep --ms=5
      pulse-blanking vsync href pclk
      sleep --ms=5
      send-frame data-pins pclk vsync href input

      configured := monitor.Latch
      with-timeout --ms=4000:
        port.read-frame: | bytes _ |
          port.stop
          // Waiting for the end of this block would take forever.
          expect-throw "INVALID_STATE": port.configure --buffer-size=128
          task::
            port.configure --buffer-size=128
            configured.set true
          sleep --ms=50
          // The other task waits, so the frame is still valid.
          expect-not configured.has-value
          expect-equals input bytes
        configured.get

      input = ByteArray 128: (it * 3 + 9) & 0xff
      expect-equals input
          capture-one port data-pins pclk vsync href input
    finally:
      port.close

test-configure-without-memory -> none:
  port := dvp.Port
      --data=DATA-PINS
      --pclk=PCLK-PIN
      --vsync=VSYNC-PIN
      --href=HREF-PIN
      --buffer-size=64
  try:
    // More than any board has.
    error := catch: port.configure --buffer-size=(64 * 1024 * 1024)
    print "Configuring without enough memory: $error"
    expect-not-null error
    // The port has no buffers now, but it still has its pins.
    expect-not port.is-closed
    expect-throw "INVALID_STATE": port.start
    expect-not port.is-started
    expect-throw "ALREADY_IN_USE": gpio.Pin PCLK-PIN --input
    // It can be used again after a successful call.
    port.configure --buffer-size=64
    port.start
    port.stop
  finally:
    port.close
  pin := gpio.Pin PCLK-PIN --input
  pin.close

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

      // Send an oversized JPEG (300 > 256) with an embedded EOI in the prefix; it must be dropped.
      oversized-jpeg := ByteArray 300: 0x44
      oversized-jpeg[0] = 0xff
      oversized-jpeg[1] = 0xd8
      oversized-jpeg[100] = 0xff
      oversized-jpeg[101] = 0xd9
      oversized-jpeg[298] = 0xff
      oversized-jpeg[299] = 0xd9
      drops-before := port.dropped-frame-count
      send-frame data-pins pclk vsync href oversized-jpeg
      sleep --ms=10
      expect port.dropped-frame-count > drops-before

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

      expect port.dropped-frame-count >= 2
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
  // Start low-frequency 50 Hz PWM first, then 20 MHz XCLK PWM to verify high-speed
  // clock selection + close/reopen timer deconfiguration.
  servo-gen := pwm.Pwm --frequency=50
  servo := servo-gen.start SERVO-PIN --duty-factor=0.1
  generator := pwm.Pwm --frequency=20_000_000
  xclk := generator.start XCLK-PIN --duty-factor=0.5
  try:
    expect servo-gen.frequency == 50
    expect generator.frequency >= 10_000_000
    with-loopback-pins: | data-pins pclk vsync href |
      port := dvp.Port.with-encoded-pins_
          --data=data-pins
          --pclk=pclk
          --vsync=vsync
          --href=href
          --buffer-size=32
          --buffer-count=1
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
    servo.close
    servo-gen.close

  // Verify deconfigure allows clean close and reopen in reverse order.
  servo-gen2 := pwm.Pwm --frequency=50
  servo2 := servo-gen2.start SERVO-PIN --duty-factor=0.2
  servo2.close
  servo-gen2.close
  gen2 := pwm.Pwm --frequency=20_000_000
  xclk2 := gen2.start XCLK-PIN --duty-factor=0.5
  expect gen2.frequency >= 10_000_000
  // Restricted flash pin must be rejected with PERMISSION_DENIED.
  expect-throw "PERMISSION_DENIED":
    gen2.start (IS-S3 ? 26 : 6) --duty-factor=0.5
  xclk2.close
  gen2.close
