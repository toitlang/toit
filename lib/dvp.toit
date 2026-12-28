// Copyright (C) 2026 Toit contributors. All rights reserved.
// Use of this source code is governed by an MIT-style license that can be
// found in the lib/LICENSE file.

import gpio
import monitor show Mutex ResourceState_

/**
Receives the frames of cameras with a parallel 8-bit interface (DVP, "digital
  video port").

A $Port only captures frames. It doesn't know anything about the image sensor.
  The clock of the sensor (`XCLK`) can be generated with the `gpio.pwm` library.
  Drivers, usually in packages, configure the registers of the sensor over I2C.

# ESP32
The port uses the `I2S0` peripheral. While the port is open, only one other I2S
  bus can be used.

Between $Port.start and $Port.stop the port needs about 35 KB of internal memory.

# ESP32-S3 and ESP32-P4
The port uses the `LCD_CAM` peripheral.

# Memory
The frame buffers are in PSRAM if there is any, and in the internal memory
  otherwise.

# Firmware
By default, only firmwares for the ESP32 and the ESP32-S3 that use PSRAM support
  this library. The option `CONFIG_TOIT_ENABLE_DVP` changes that when building a
  firmware.

# Examples

```
import dvp

main:
  port := dvp.Port
      --data=[5, 18, 19, 21, 36, 39, 34, 35]
      --pclk=22
      --vsync=25
      --href=23
      --buffer-size=65536
      --jpeg
  port.start
  try:
    port.read-frame: | bytes/ByteArray timestamp-us/int |
      // The bytes are only valid inside of this block.
      print "Captured $bytes.size bytes at $timestamp-us us"
  finally:
    port.close
```
*/

/**
A port that receives frames from a camera with a parallel 8-bit interface.
*/
class Port:
  /**
  All bytes are stored in the order in which the camera sends them.

  This is the only packing that can be used for JPEG frames.
  */
  static PACKING-NONE ::= 0
  /**
  The two bytes of each pair are swapped.

  Converts, for example, big-endian RGB565 pixels to little-endian ones.
  The buffer size must be even.
  */
  static PACKING-SWAP-PAIRS ::= 1
  /**
  Only the bytes 0, 2, 4, ... of a frame are stored.

  Extracts, for example, the brightness from `YUYV` pixels.
  */
  static PACKING-EVEN-BYTES ::= 2
  /**
  Only the bytes 1, 3, 5, ... of a frame are stored.

  Extracts, for example, the brightness from `UYVY` pixels.
  */
  static PACKING-ODD-BYTES ::= 3

  static FRAME-READY-STATE_ ::= 1 << 0
  static STOPPED-STATE_ ::= 1 << 1

  static FLAG-JPEG_ ::= 1 << 0
  static FLAG-GRAB-LATEST_ ::= 1 << 1
  static FLAG-INVERT-PCLK_ ::= 1 << 2
  static FLAG-INVERT-VSYNC_ ::= 1 << 3
  static FLAG-INVERT-HREF_ ::= 1 << 4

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
  Constructs a port and allocates its frame buffers.

  The $data list contains the GPIO numbers of the 8 data pins, from `D0` (the
    least significant bit) to `D7`. All pins, including $pclk, $vsync and $href,
    must be different. They are reserved until $close is called.

  By default, the data is sampled on the rising edge of $pclk, is valid while
    $href is high, and a frame starts at the falling edge of $vsync. Use
    $invert-pclk, $invert-vsync and $invert-href for cameras that use the
    opposite polarity.

  The remaining parameters describe the format of the frames. They can be
    changed later with $configure.

  Each of the $buffer-count (1 to 3) buffers holds one frame of up to
    $buffer-size bytes. The $buffer-size must be at least 16.

  If $jpeg is true, then $buffer-size is the maximum size of a frame. Frames that
    are larger, or that don't have valid JPEG markers at the start and the end,
    are dropped.
  If $jpeg is false, then $buffer-size is the exact size of a frame, after
    applying the $packing. Frames with a different size are dropped.

  The $packing determines which bytes are stored, and in which order. It must be
    one of $PACKING-NONE, $PACKING-SWAP-PAIRS, $PACKING-EVEN-BYTES, or
    $PACKING-ODD-BYTES. For JPEG frames, only $PACKING-NONE is allowed.
    On the ESP32-S3 and the ESP32-P4, each buffer needs $buffer-size * 2 bytes of
    memory for $PACKING-EVEN-BYTES and $PACKING-ODD-BYTES.

  If $grab-latest is true, then a new frame replaces the oldest unread one if all
    buffers are full. Otherwise new frames are dropped until a frame has been read.
    A port with a single buffer can't replace frames: the parameter is false by
    default if $buffer-count is 1, and must not be true.

  See $dropped-frame-count for the number of dropped and replaced frames.
  */
  constructor
      --data/List
      --pclk/int
      --vsync/int
      --href/int
      --buffer-size/int
      --buffer-count/int=2
      --jpeg/bool=false
      --packing/int=PACKING-NONE
      --grab-latest/bool=(buffer-count > 1)
      --invert-pclk/bool=false
      --invert-vsync/bool=false
      --invert-href/bool=false:
    validate-pins_ data pclk vsync href
    validate-format_ buffer-size buffer-count jpeg packing grab-latest
    init_
        data
        pclk
        vsync
        href
        buffer-size
        buffer-count
        jpeg
        packing
        grab-latest
        invert-pclk
        invert-vsync
        invert-href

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
      --packing/int=PACKING-NONE
      --grab-latest/bool=(buffer-count > 1)
      --invert-pclk/bool=false
      --invert-vsync/bool=false
      --invert-href/bool=false:
    encoded-data := List data.size: encode-pin_ data[it]
    encoded-pclk := encode-pin_ pclk
    encoded-vsync := encode-pin_ vsync
    encoded-href := encode-pin_ href
    plain-data := List data.size: decode-plain-pin_ encoded-data[it]
    plain-pclk := decode-plain-pin_ encoded-pclk
    plain-vsync := decode-plain-pin_ encoded-vsync
    plain-href := decode-plain-pin_ encoded-href
    validate-pins_ plain-data plain-pclk plain-vsync plain-href
    validate-format_ buffer-size buffer-count jpeg packing grab-latest
    init_
        encoded-data
        encoded-pclk
        encoded-vsync
        encoded-href
        buffer-size
        buffer-count
        jpeg
        packing
        grab-latest
        invert-pclk
        invert-vsync
        invert-href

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

  static validate-format_
      buffer-size/int
      buffer-count/int
      jpeg/bool
      packing/int
      grab-latest/bool -> none:
    if buffer-size < 16: throw "INVALID_ARGUMENT"
    if not 1 <= buffer-count <= 3: throw "INVALID_ARGUMENT"
    if not PACKING-NONE <= packing <= PACKING-ODD-BYTES: throw "INVALID_ARGUMENT"
    if jpeg and packing != PACKING-NONE: throw "INVALID_ARGUMENT"
    if packing == PACKING-SWAP-PAIRS and buffer-size % 2 != 0: throw "INVALID_ARGUMENT"
    if grab-latest and buffer-count == 1: throw "INVALID_ARGUMENT"

  static format-flags_ jpeg/bool grab-latest/bool -> int:
    return (jpeg ? FLAG-JPEG_ : 0) | (grab-latest ? FLAG-GRAB-LATEST_ : 0)

  static validate-pins_ data/List pclk/int vsync/int href/int -> none:
    if data.size != 8: throw "INVALID_ARGUMENT"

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
      packing/int
      grab-latest/bool
      invert-pclk/bool
      invert-vsync/bool
      invert-href/bool -> none:
    flags := (format-flags_ jpeg grab-latest)
        | (invert-pclk ? FLAG-INVERT-PCLK_ : 0)
        | (invert-vsync ? FLAG-INVERT-VSYNC_ : 0)
        | (invert-href ? FLAG-INVERT-HREF_ : 0)
    data-array := Array_ 8: encoded-data[it]
    resource := dvp-create_
        dvp-resource-group_
        data-array
        encoded-pclk
        encoded-vsync
        encoded-href
        buffer-size
        buffer-count
        packing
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

  /** Whether this port is closed. */
  is-closed -> bool:
    return not resource_

  /** Whether this port is started. */
  is-started -> bool:
    return started_

  /**
  Changes the format of the frames.

  The port must be stopped. The pins stay reserved, and their polarity doesn't
    change. This way, a driver can switch the resolution or the pixel format of
    a camera without closing the port.

  See the constructor for the parameters. Parameters that aren't given get their
    default value, not the one of the previous format.

  Waits for the end of the block of $read-frame if another task still uses a frame.
    Throws "INVALID_STATE" if it is called inside of this block.

  Existing buffers are used again if their size and their number don't change.
    Otherwise, they are freed before the new ones are allocated, as there is often
    not enough memory for both. If this allocation fails, then this method
    throws, and the port is left without buffers: it still owns its pins, but
    $start throws "INVALID_STATE" until a call to this method succeeds, for
    example one with the previous format.
  Invalid arguments don't change anything.
  */
  configure -> none
      --buffer-size/int
      --buffer-count/int=2
      --jpeg/bool=false
      --packing/int=PACKING-NONE
      --grab-latest/bool=(buffer-count > 1):
    validate-format_ buffer-size buffer-count jpeg packing grab-latest
    if not resource_: throw "CLOSED"
    if started_: throw "INVALID_STATE"
    if identical lease-task_ Task.current: throw "INVALID_STATE"
    // A reader has the read-mutex while it uses a frame. It may close the port
    // in the meantime, so the read-mutex must be taken first.
    read-mutex_.do:
      close-mutex_.do:
        if not resource_: throw "CLOSED"
        if started_: throw "INVALID_STATE"
        dvp-configure_
            resource_
            buffer-size
            buffer-count
            packing
            format-flags_ jpeg grab-latest

  /**
  Starts capturing frames.

  The first frame is the one that starts after this call. There are no partial
    frames.

  Does nothing if the port is already started.

  Throws "INVALID_STATE" if the last call to $configure couldn't allocate the
    frame buffers.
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
  Stops capturing frames, and discards all unread frames.

  On the ESP32, this frees the internal memory that is needed for the DMA. The
    frame buffers stay allocated.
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
  Calls the $block with the next frame.

  The $block receives the bytes of the frame (a $ByteArray) and the time at which
    the frame was complete (an integer, in microseconds). It is a time of the
    clock $Time.monotonic-us.

  The bytes aren't copied. They are only valid during the execution of the $block.
    Afterwards the byte array is empty, as the buffer is used for another frame.
    Use `bytes.copy` to keep the data.

  Waits until a frame is available. Use $with-timeout to limit the time.

  Throws "INVALID_STATE" if the port isn't started, if it is stopped while
    this method waits, or if this method is called inside of the $block.
  Throws "CLOSED" if the port is closed.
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

  /**
  The number of frames that were dropped since the port was created.

  Counts frames that had a wrong size or were damaged, frames for which no buffer
    was free, and frames that were replaced by newer ones.
  */
  dropped-frame-count -> int:
    if not resource_: throw "CLOSED"
    return dvp-dropped-frame-count_ resource_

  /**
  Closes this port and releases the pins and the buffers.

  A byte array that is still used by the block of $read-frame becomes empty.

  Does nothing if the port is already closed.
  */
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

dvp-create_ group data pclk vsync href buffer-size buffer-count packing flags:
  #primitive.dvp.create

dvp-destroy_ group resource:
  #primitive.dvp.destroy

dvp-start_ resource:
  #primitive.dvp.start

dvp-stop_ resource:
  #primitive.dvp.stop

dvp-configure_ resource buffer-size buffer-count packing flags:
  #primitive.dvp.configure

dvp-acquire-frame_ resource:
  #primitive.dvp.acquire_frame

dvp-release-frame_ resource leased-bytes:
  #primitive.dvp.release_frame

dvp-dropped-frame-count_ resource:
  #primitive.dvp.dropped_frame_count
