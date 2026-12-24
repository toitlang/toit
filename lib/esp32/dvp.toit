// Copyright (C) 2026 Toit contributors. All rights reserved.
// Use of this source code is governed by an MIT-style license that can be
// found in the lib/LICENSE file.

import gpio
import monitor show Mutex ResourceState_

/**
8-bit parallel Digital Video Port (DVP) camera capture for ESP32 targets.

This module exposes the sensor-agnostic hardware capture engine ($Port) backed
  by `I2S0` parallel camera slave DMA on classic ESP32 or `cam_hal`/`cam_ll` +
  GDMA on ESP32-S3 and ESP32-P4. Clock generation (`XCLK`), SCCB control (`I2C`),
  and sensor register configuration live in pure Toit packages on top of $Port.

# Examples

```
import esp32.dvp

main:
  port := dvp.Port
      --data=[5, 18, 19, 21, 36, 39, 34, 35]
      --pclk=22
      --vsync=25
      --href=23
      --buffer-size=65536
      --buffer-count=2
      --jpeg=true
      --grab-latest=true
  port.start
  try:
    port.read-frame: | bytes/ByteArray timestamp-us/int |
      // `bytes` is a zero-copy view leased for the duration of this block.
      print "Captured $bytes.size bytes at $timestamp-us us"
  finally:
    port.close
```
*/

/**
A parallel 8-bit DVP camera capture port.

A $Port reserves the configured data and synchronization GPIO pins (and `I2S0`
  on classic ESP32 or `LCD_CAM` on ESP32-S3) until $close is called.
*/
class Port:
  static FRAME-READY-STATE_ ::= 1 << 0
  static STOPPED-STATE_ ::= 1 << 1

  static FLAG-JPEG_ ::= 1 << 0
  static FLAG-GRAB-LATEST_ ::= 1 << 1
  static FLAG-PCLK-INVERT_ ::= 1 << 2
  static FLAG-VSYNC-INVERT_ ::= 1 << 3
  static FLAG-HREF-INVERT_ ::= 1 << 4
  static FLAG-BYTE-SWAP_ ::= 1 << 5

  resource_ := null
  state_/ResourceState_? := null
  started_/bool := false
  epoch_/int := 0
  read-mutex_/Mutex ::= Mutex
  close-mutex_/Mutex ::= Mutex
  in-lease_/bool := false
  lease-task_/Task? := null
  leased-bytes_/ByteArray? := null

  /**
  Constructs a parallel 8-bit DVP capture port.

  The $data list must contain 8 distinct GPIO numbers ordered from `D0` (LSB) to
    `D7` (MSB). Together with $pclk, $vsync, and $href, all 11 pins are reserved
    transactionally and released when $close is called.

  Each frame slot is allocated for up to $buffer-size output bytes (in PSRAM
    when available, falling back to internal RAM). On classic ESP32, the
    internal DMA bounce ring is only allocated between $start and $stop.
    The $buffer-size must be at least 16.

  If $jpeg is true, $buffer-size is the maximum compressed frame size in bytes:
    frames are delimited by `VSYNC`, validated/trimmed to the JPEG `SOI`
    (`0xFF 0xD8`) .. `EOI` (`0xFF 0xD9`) bounds, and dropped if they overflow
    $buffer-size or lack valid markers.
  If $jpeg is false, $buffer-size is the exact expected output byte count per
    frame (with optional $byte-stride subsampling such as `2` to extract
    `Y`-only grayscale from `YUYV`); any raw frame whose received byte count
    does not match $buffer-size exactly is dropped and counted in
    $dropped-frames.

  When $grab-latest is true (the default), full ring buffers overwrite the oldest
    unread frame instead of stalling incoming frames. This needs a $buffer-count
    of at least 2. With a single buffer, the first frame stays until it is read,
    and all frames that arrive in the meantime are dropped.

  By default, pixel data is sampled on the rising edge of `PCLK`
    ($pclk-invert is false), active pixels are gated while `HREF` is high
    ($href-invert is false), and frames begin on the active high-to-low blanking
    transition of `VSYNC` ($vsync-invert is false). Setting any invert flag flips
    the polarity of that control signal.

  When $byte-swap is true on raw frames ($jpeg is false), adjacent byte pairs are
    swapped when $byte-stride is `1` (requiring an even $buffer-size), or
    odd-indexed bytes are kept instead of even-indexed bytes when $byte-stride
    is `2` (e.g., to extract luminance from `UYVY` instead of `YUYV`).
  */
  constructor
      --data/List
      --pclk/int
      --vsync/int
      --href/int
      --buffer-size/int
      --buffer-count/int=2
      --jpeg/bool=false
      --grab-latest/bool=true
      --pclk-invert/bool=false
      --vsync-invert/bool=false
      --href-invert/bool=false
      --byte-swap/bool=false
      --byte-stride/int=1:
    validate-args_
        data
        pclk
        vsync
        href
        buffer-size
        buffer-count
        byte-stride
        --jpeg=jpeg
        --byte-swap=byte-swap
    init_
        data
        pclk
        vsync
        href
        buffer-size
        buffer-count
        jpeg
        grab-latest
        pclk-invert
        vsync-invert
        href-invert
        byte-swap
        byte-stride

  /**
  Constructs a DVP capture port accepting encoded pin values or $gpio.Pin
    instances (primarily for GPIO-matrix loopback testing).
  */
  constructor.with-encoded-pins_
      --data/List
      --pclk/any
      --vsync/any
      --href/any
      --buffer-size/int
      --buffer-count/int=2
      --jpeg/bool=false
      --grab-latest/bool=true
      --pclk-invert/bool=false
      --vsync-invert/bool=false
      --href-invert/bool=false
      --byte-swap/bool=false
      --byte-stride/int=1:
    encoded-data := List data.size: encode-pin_ data[it]
    encoded-pclk := encode-pin_ pclk
    encoded-vsync := encode-pin_ vsync
    encoded-href := encode-pin_ href
    plain-data := List data.size: decode-plain-pin_ encoded-data[it]
    plain-pclk := decode-plain-pin_ encoded-pclk
    plain-vsync := decode-plain-pin_ encoded-vsync
    plain-href := decode-plain-pin_ encoded-href
    validate-args_
        plain-data
        plain-pclk
        plain-vsync
        plain-href
        buffer-size
        buffer-count
        byte-stride
        --jpeg=jpeg
        --byte-swap=byte-swap
    init_
        encoded-data
        encoded-pclk
        encoded-vsync
        encoded-href
        buffer-size
        buffer-count
        jpeg
        grab-latest
        pclk-invert
        vsync-invert
        href-invert
        byte-swap
        byte-stride

  static encode-pin_ value/any -> int:
    if value is int:
      if not 0 <= value < 64: throw "INVALID_ARGUMENT"
      return value
    if value is gpio.Pin:
      num := (value as gpio.Pin).num
      if not 0 <= num < 64: throw "INVALID_ARGUMENT"
      return -(num + 2)
    throw "INVALID_ARGUMENT"

  static decode-plain-pin_ encoded/int -> int:
    if encoded >= 0: return encoded
    return -encoded - 2

  static validate-args_
      data/List
      pclk/int
      vsync/int
      href/int
      buffer-size/int
      buffer-count/int
      byte-stride/int
      --jpeg/bool
      --byte-swap/bool -> none:
    if data.size != 8: throw "INVALID_ARGUMENT"
    if buffer-size < 16: throw "INVALID_ARGUMENT"
    if not 1 <= buffer-count <= 3: throw "INVALID_ARGUMENT"
    if byte-stride != 1 and byte-stride != 2: throw "INVALID_ARGUMENT"
    if jpeg and byte-swap: throw "INVALID_ARGUMENT"
    if byte-swap and byte-stride == 1 and (buffer-size & 1) != 0:
      throw "INVALID_ARGUMENT"

    seen := {}
    for i := 0; i < 8; i++:
      pin := data[i]
      if pin is not int: throw "INVALID_ARGUMENT"
      if not 0 <= pin < 64: throw "INVALID_ARGUMENT"
      seen.add pin
    if not 0 <= pclk < 64 or not 0 <= vsync < 64 or not 0 <= href < 64:
      throw "INVALID_ARGUMENT"
    seen.add pclk
    seen.add vsync
    seen.add href
    if seen.size != 11: throw "INVALID_ARGUMENT"

  init_
      encoded-data/List
      encoded-pclk/int
      encoded-vsync/int
      encoded-href/int
      buffer-size/int
      buffer-count/int
      jpeg/bool
      grab-latest/bool
      pclk-invert/bool
      vsync-invert/bool
      href-invert/bool
      byte-swap/bool
      byte-stride/int -> none:
    flags := (jpeg ? FLAG-JPEG_ : 0)
        | (grab-latest ? FLAG-GRAB-LATEST_ : 0)
        | (pclk-invert ? FLAG-PCLK-INVERT_ : 0)
        | (vsync-invert ? FLAG-VSYNC-INVERT_ : 0)
        | (href-invert ? FLAG-HREF-INVERT_ : 0)
        | (byte-swap ? FLAG-BYTE-SWAP_ : 0)
    data-array := Array_ 8: encoded-data[it]
    resource := dvp-create_
        dvp-resource-group_
        data-array
        encoded-pclk
        encoded-vsync
        encoded-href
        buffer-size
        buffer-count
        byte-stride
        flags
    resource_ = resource
    state/ResourceState_? := null
    finalizer-added := false
    initialized := false
    try:
      state = ResourceState_ dvp-resource-group_ resource
      state_ = state
      add-finalizer this:: close
      finalizer-added = true
      initialized = true
    finally:
      if not initialized:
        critical-do --no-respect-deadline:
          if state: state.dispose
          dvp-destroy_ dvp-resource-group_ resource
          resource_ = null
          if finalizer-added: remove-finalizer this

  /**
  Starts DVP frame capture.

  Synchronizes to the next vertical blanking edge before arming DMA so the first
    delivered frame is never aligned mid-frame. On classic ESP32, this allocates
    the internal DMA bounce ring.
  */
  start -> none:
    close-mutex_.do:
      if not resource_: throw "CLOSED"
      if started_: return
      critical-do --no-respect-deadline:
        epoch_++
        // Do not clear STOPPED-STATE_ here: a reader blocked during a stop/start
        // transition without yielding must still wake and observe the epoch change.
        state_.clear-state FRAME-READY-STATE_
        dvp-start_ resource_
        started_ = true

  /**
  Stops DVP frame capture and discards any unread queued frames.

  On classic ESP32, this frees the internal DMA bounce ring so internal DMA RAM
    is available while the camera is idle.
  */
  stop -> none:
    // Taking the mutex would throw in a canceled task.
    critical-do --no-respect-deadline: stop_

  stop_ -> none:
    close-mutex_.do:
      if not resource_: throw "CLOSED"
      critical-do --no-respect-deadline:
        started_ = false
        epoch_++
        dvp-stop_ resource_
        state_.clear-state FRAME-READY-STATE_

  /**
  Leases the next captured frame to $block without copying the frame buffer.

  The $block receives `(bytes/ByteArray, timestamp-us/int)`.
  `bytes` points directly into the native DMA frame slot and is valid only
    while $block is executing. Once $block returns (or throws), `bytes` is
    neutered to length 0 before the slot returns to DMA. Callers must NOT escape
    `bytes` (or slices of `bytes`) into background tasks or retain references
    beyond the dynamic extent of $block; use `bytes.copy` if long-lived storage
    is required.

  This call blocks until a frame is available. Wrap it in `with-timeout` when
    a bounded wait is desired (for example, `with-timeout --ms=5000: port.read-frame: ...`).

  Throws `"INVALID_STATE"` if the port is not started (including if $stop is
    called while waiting for a frame, even if followed immediately by $start),
    or if called recursively from within an active $block. Throws `"CLOSED"` if
    $close is called.
  */
  read-frame [block] -> any:
    if not resource_: throw "CLOSED"
    if not started_: throw "INVALID_STATE"
    if identical lease-task_ Task.current: throw "INVALID_STATE"
    start-epoch := epoch_
    return read-mutex_.do:
      if in-lease_: throw "INVALID_STATE"
      acquired/Array_? := null
      while not acquired:
        if not resource_: throw "CLOSED"
        if not started_ or epoch_ != start-epoch: throw "INVALID_STATE"
        acquired = dvp-acquire-frame_ resource_
        if not acquired:
          state_.clear-state FRAME-READY-STATE_
          if not resource_: throw "CLOSED"
          if not started_ or epoch_ != start-epoch: throw "INVALID_STATE"
          acquired = dvp-acquire-frame_ resource_
          if not acquired:
            bits := state_.wait-for-state (FRAME-READY-STATE_ | STOPPED-STATE_)
            if not resource_: throw "CLOSED"
            if (bits & STOPPED-STATE_) != 0:
              state_.clear-state STOPPED-STATE_
            if not started_ or epoch_ != start-epoch: throw "INVALID_STATE"

      bytes/ByteArray := acquired[0]
      timestamp-us/int := acquired[1]
      in-lease_ = true
      lease-task_ = Task.current
      leased-bytes_ = bytes
      try:
        return block.call bytes timestamp-us
      finally:
        critical-do --no-respect-deadline:
          release-leased_

  /** Returns the cumulative number of frames dropped due to overflow or invalid JPEG framing. */
  dropped-frames -> int:
    if not resource_: throw "CLOSED"
    return dvp-dropped-frames_ resource_

  /** Stops capture, neuters any active leased buffer, and releases pins and buffers. */
  close -> none:
    // Taking the mutex would throw in a canceled task.
    critical-do --no-respect-deadline: close_

  close_ -> none:
    close-mutex_.do:
      if not resource_: return
      critical-do --no-respect-deadline:
        started_ = false
        release-leased_
        state_.dispose
        dvp-destroy_ dvp-resource-group_ resource_
        resource_ = null
        remove-finalizer this

  release-leased_ -> none:
    bytes := leased-bytes_
    leased-bytes_ = null
    lease-task_ = null
    in-lease_ = false
    if bytes and resource_:
      dvp-release-frame_ resource_ bytes

dvp-resource-group_ ::= dvp-init_

dvp-init_:
  #primitive.dvp.init

dvp-create_ group data pclk vsync href buffer-size buffer-count byte-stride flags:
  #primitive.dvp.create

dvp-destroy_ group resource:
  #primitive.dvp.destroy

dvp-start_ resource:
  #primitive.dvp.start

dvp-stop_ resource:
  #primitive.dvp.stop

dvp-acquire-frame_ resource:
  #primitive.dvp.acquire_frame

dvp-release-frame_ resource leased-bytes:
  #primitive.dvp.release_frame

dvp-dropped-frames_ resource:
  #primitive.dvp.dropped_frames
