// Copyright (C) 2020 Toitware ApS. All rights reserved.
// Use of this source code is governed by an MIT-style license that can be
// found in the lib/LICENSE file.

import gpio
import io
import monitor show Mutex ResourceState_
import serial

/**
I2C is a serial communication bus able to address multiple devices along the same 2-wire bus.

To set up an I2C bus:
```
import i2c

SDA ::= 21
SCL ::= 22

main:
  bus := i2c.Bus
    --sda=SDA
    --scl=SCL
```

An I2C bus can be associated with a number of devices. Each device must have a unique I2C address. The address can be found in the datasheet for the selected peripheral - it's a 7-bit integer.

In case of the Bosch [BME280 sensor](https://cdn.sparkfun.com/assets/e/7/3/b/1/BME280_Datasheet.pdf), the address is `0x76`:

```
  device := bus.device 0x76
```

# ESP32 target support

All supported ESP32 variants can use $Target. The target features differ:

- ESP32 supports 7-bit and 10-bit addresses. It does not support general-call
  broadcast or clock stretching while waiting for a target response, so it
  requires dynamic read responses to be queued before the controller starts
  reading. The configured default response is always available.
- ESP32-S2 supports only 7-bit addresses and does not support general-call
  broadcast. It supports response-time clock stretching.
- ESP32-C3, ESP32-C6, ESP32-P4, and ESP32-S3 support 7-bit and 10-bit
  addresses, general-call broadcast, and response-time clock stretching.

General-call broadcast cannot be combined with a 10-bit target address.
*/

/** The default frequency for I2C communication. 400kHz. */
DEFAULT-FREQUENCY ::= 400_000

/** Default native buffer size for an I2C target. */
DEFAULT-TARGET-BUFFER-SIZE ::= 256

/** Maximum size of an I2C target default response. */
MAX-DEFAULT-RESPONSE-SIZE ::= 32

/** Default maximum time for producing a stretched target response. */
DEFAULT-TARGET-RESPONSE-TIMEOUT-US ::= 50_000

CONTROLLER-RESULT-OK_ ::= 0
CONTROLLER-RESULT-NACK_ ::= 1
CONTROLLER-RESULT-TIMEOUT_ ::= 2

validate-target-address_ address/int address-bit-size/int broadcast/bool -> none:
  if address-bit-size != 7 and address-bit-size != 10: throw "INVALID_ARGUMENT"
  limit := (1 << address-bit-size) - 1
  if not 0 <= address <= limit: throw "INVALID_ARGUMENT"
  if broadcast and address-bit-size == 10: throw "INVALID_ARGUMENT"

/**
An addressable I2C target.

A target receives complete controller write transactions with $read and queues
  bytes for controller read transactions with $write.
*/
class Target:
  static RECEIVE-STATE_ ::= 1 << 0
  static REQUEST-STATE_ ::= 1 << 1
  static OVERFLOW-STATE_ ::= 1 << 2

  resource_ := null
  state_ := null
  write-mutex_/Mutex ::= Mutex
  serving-read-requests_/bool := false
  writing-response_/bool := false
  reported-dropped-receive-count_/int := 0

  /**
  Constructs an I2C target on the $sda and $scl GPIOs.

  The $address is either a 7-bit or 10-bit address, selected with
    $address-bit-size. The pins are reserved until $close is called.

  $send-buffer-size is the number of native bytes available for responses to
    controller reads. $receive-buffer-size is both the largest controller
    write transaction that can be received and the approximate amount of
    native space used to queue unread transactions.

  $default-response is served when no response has been queued and no
    $serve-read-requests handler is active. It must contain between 1 and
    $MAX-DEFAULT-RESPONSE-SIZE bytes. If omitted, the default response is 32
    bytes of `0xff`. On targets with response-time clock stretching, the
    response repeats if a controller reads beyond it. The original ESP32 can
    only guarantee the first response (at most 32 bytes) of a transaction.

  If $pull-up is true, the weak internal pull-ups are enabled. External
    pull-ups are recommended for normal and fast bus speeds.

  $broadcast makes the target acknowledge the general-call address. See the
    ESP32 target support section above for availability. It cannot be combined
    with a 10-bit address.

  */
  constructor
      --sda/int
      --scl/int
      --address/int
      --address-bit-size/int=7
      --send-buffer-size/int=DEFAULT-TARGET-BUFFER-SIZE
      --receive-buffer-size/int=DEFAULT-TARGET-BUFFER-SIZE
      --default-response/ByteArray?=null
      --pull-up/bool=false
      --broadcast/bool=false:
    validate-target-address_ address address-bit-size broadcast
    if send-buffer-size <= 0 or receive-buffer-size <= 0: throw "INVALID_ARGUMENT"
    response := default-response or ByteArray MAX-DEFAULT-RESPONSE-SIZE --initial=0xff
    if response.size == 0 or response.size > MAX-DEFAULT-RESPONSE-SIZE:
      throw "INVALID_ARGUMENT"

    // First, so that somebody closes the target if there isn't enough memory for the
    // steps after its creation. The 'finally' below often fails then, too.
    resource_ = create-with-finalizer_ this (:: close):
      i2c-target-create_
          target-resource-group_
          sda
          scl
          address-bit-size
          address
          send-buffer-size
          receive-buffer-size
          pull-up
          false
          broadcast
          response
    try:
      state_ = ResourceState_ target-resource-group_ resource_
    finally:
      if not state_: close

  /**
  Returns the next complete controller write transaction, or null if none is
    queued.

  Transaction boundaries are preserved. An overflow is reported by throwing
    `OVERFLOW`; $dropped-receive-count provides the cumulative count.
  */
  try-read -> ByteArray?:
    if not resource_: throw "CLOSED"
    check-receive-overflow_
    return i2c-target-receive_ resource_

  /** Waits for and returns the next complete controller write transaction. */
  read -> ByteArray:
    while true:
      state_.clear-state RECEIVE-STATE_ | OVERFLOW-STATE_
      // Check after the call to 'clear-state', since it can yield to a task that
      // closes the target.
      if not resource_: throw "CLOSED"
      check-receive-overflow_
      result := i2c-target-receive_ resource_
      if result: return result
      state_.wait-for-state RECEIVE-STATE_ | OVERFLOW-STATE_

  /**
  Queues as many bytes as currently fit for a controller read.

  Returns the number of bytes queued. This method does not wait. Throws
    `INVALID_STATE` while $serve-read-requests is active.
  */
  try-write bytes/ByteArray -> int:
    if not resource_: throw "CLOSED"
    if serving-read-requests_ or writing-response_: throw "INVALID_STATE"
    return i2c-target-write_ resource_ bytes 0

  /**
  Queues all $bytes for controller reads.

  If the native send buffer fills, this method waits until a controller asks
    for more data.
  */
  write bytes/ByteArray -> none:
    write-mutex_.do:
      if not resource_: throw "CLOSED"
      writing-response_ = true
      try:
        write_ bytes
      finally:
        writing-response_ = false

  /**
  Serves controller read requests with responses returned by $block.

  The block must return a $ByteArray. It is called again when the controller
    consumes the response and continues reading. An empty response calls the
    block again while the controller remains waiting. If the controller ends
    the transaction before consuming the response, the unused tail is
    discarded and the block is called for the next read transaction.

  $response-timeout-us bounds each call to $block. If the block does not produce
    a response in time, this method throws `DEADLINE_EXCEEDED` and restores the
    default response, releasing a controller that is waiting for data. The block
    must not suppress task deadlines for longer than this interval.

  While this method is active, the configured default response is suppressed.
    If the block throws or performs a non-local return, the default response is
    restored. A controller already waiting for a response is released with the
    default response.

  This method requires response-time clock stretching and is not supported on
    the original ESP32. Use $write to queue responses there.
  */
  serve-read-requests
      --response-timeout-us/int=DEFAULT-TARGET-RESPONSE-TIMEOUT-US
      [block] -> none:
    if response-timeout-us <= 0: throw "INVALID_ARGUMENT"
    write-mutex_.do:
      if not resource_: throw "CLOSED"
      serving-read-requests_ = true
      activated := false
      try:
        critical-do --no-respect-deadline:
          i2c-target-set-handler-mode_ resource_ true
          activated = true
        while true:
          state_.clear-state REQUEST-STATE_
          if not resource_: throw "CLOSED"
          count := i2c-target-take-request-count_ resource_
          if count == 0:
            state_.wait-for-state REQUEST-STATE_
            continue

          while true:
            response/ByteArray := with-timeout --us=response-timeout-us: block.call
            if response.size == 0: continue
            write_ response
            break
      finally:
        critical-do --no-respect-deadline:
          try:
            if activated and resource_:
              i2c-target-set-handler-mode_ resource_ false
              // Ignore requests that were satisfied by restoring the fallback.
              i2c-target-take-request-count_ resource_
          finally:
            serving-read-requests_ = false

  write_ bytes/ByteArray -> none:
    if bytes.size == 0: return
    pending := false
    critical-do --no-respect-deadline:
      i2c-target-set-write-pending_ resource_ true
      pending = true
    try:
      offset := 0
      while offset < bytes.size:
        state_.clear-state REQUEST-STATE_
        if not resource_: throw "CLOSED"
        written := i2c-target-write_ resource_ bytes offset
        offset += written
        if offset == bytes.size: return
        state_.wait-for-state REQUEST-STATE_
    finally:
      critical-do --no-respect-deadline:
        if pending and resource_:
          i2c-target-set-write-pending_ resource_ false

  /** Number of controller write transactions dropped due to buffer overflow. */
  dropped-receive-count -> int:
    if not resource_: throw "CLOSED"
    return i2c-target-dropped-receive-count_ resource_

  /** Closes the target and releases its pins and native buffers. */
  close -> none:
    if not resource_: return
    critical-do --no-respect-deadline:
      if state_: state_.dispose
      i2c-target-close_ target-resource-group_ resource_
      resource_ = null
      remove-finalizer this

  check-receive-overflow_ -> none:
    count := i2c-target-dropped-receive-count_ resource_
    if count != reported-dropped-receive-count_:
      reported-dropped-receive-count_ = count
      throw "OVERFLOW"

/**
An I2C target backed by a native register array.

Controller writes start with a one- or two-byte, big-endian register address.
  Any following bytes update consecutive registers. A write containing only
  the address selects the first register for a subsequent controller read.
  A write containing data leaves the selected register immediately after the
  last byte written.
  Controller reads are answered directly from native memory without waiting
  for a Toit task, and advance the selected register by the number of bytes
  actually read. Controller accesses wrap at the end of the register array.

The native array is initialized to zero. Toit code can access it with indexing,
  $read, and $write while the target is active. Individual byte accesses are
  atomic, but multi-byte accesses are not snapshots of a controller transaction.
  Coordinate the two sides if multi-byte values must be observed consistently.

Register targets require an I2C peripheral with address-match clock stretching
  and are not supported on the original ESP32.
*/
class RegisterTarget:
  resource_ := null
  size/int ::= ?

  /**
  Constructs a register-backed I2C target on the $sda and $scl GPIOs.

  $register-count is the number of native register bytes. The
    $register-address-byte-size is the number of address bytes in the controller
    protocol and must be 1 or 2. A one-byte address can select at most 256
    registers; a two-byte address can select at most 65,536.

  $receive-buffer-size is the largest complete controller write transaction
    that can update the registers. Writes exceeding it are discarded.

  The I2C address, pull-up, and broadcast options have the same meaning as for
    $Target.
  */
  constructor
      --sda/int
      --scl/int
      --address/int
      --address-bit-size/int=7
      --register-count/int=256
      --register-address-byte-size/int=1
      --receive-buffer-size/int=DEFAULT-TARGET-BUFFER-SIZE
      --pull-up/bool=false
      --broadcast/bool=false:
    validate-target-address_ address address-bit-size broadcast
    if register-address-byte-size != 1 and register-address-byte-size != 2: throw "INVALID_ARGUMENT"
    register-limit := 1 << (register-address-byte-size * 8)
    if not 0 < register-count <= register-limit: throw "INVALID_ARGUMENT"
    if receive-buffer-size < register-address-byte-size: throw "INVALID_ARGUMENT"

    size = register-count
    // First, so that somebody closes the target if there isn't enough memory for it.
    resource_ = create-with-finalizer_ this (:: close):
      i2c-register-target-create_
          resource-group_
          sda
          scl
          address-bit-size
          address
          register-count
          register-address-byte-size
          receive-buffer-size
          pull-up
          false
          broadcast

  /** Returns the byte stored at $index. */
  operator [] index/int -> int:
    if not resource_: throw "CLOSED"
    return i2c-register-target-get_ resource_ index

  /** Stores $value at $index and returns it. */
  operator []= index/int value/int -> int:
    if not resource_: throw "CLOSED"
    return i2c-register-target-set_ resource_ index value

  /** Returns $count consecutive register bytes starting at $index. */
  read index/int count/int -> ByteArray:
    if not resource_: throw "CLOSED"
    if count < 0: throw "OUT_OF_BOUNDS"
    return i2c-register-target-read_ resource_ index count

  /** Writes $bytes to consecutive registers starting at $index. */
  write index/int bytes/ByteArray -> none:
    if not resource_: throw "CLOSED"
    i2c-register-target-write_ resource_ index bytes

  /** Number of controller write transactions discarded due to overflow. */
  dropped-write-count -> int:
    if not resource_: throw "CLOSED"
    return i2c-register-target-dropped-write-count_ resource_

  /** Closes the target and releases its pins and native register array. */
  close -> none:
    if not resource_: return
    critical-do --no-respect-deadline:
      i2c-register-target-close_ resource-group_ resource_
      resource_ = null
      remove-finalizer this

/**
Bus for communicating using I2C.

Controller operations from multiple tasks are serialized on this bus.
*/
class Bus:
  static CONTROLLER-DONE-STATE_ ::= 1 << 0

  resource_ := null
  state_ := null
  mutex_/Mutex ::= Mutex
  devices_ := {:}
  frequency_/int
  closing_/bool := false

  /**
  Deprecated. Use $(constructor --sda --scl --pull-up) instead.

  The $sda-pullup is not fully supported anymore. If either is
    true, then both are pulled up.
  */
  // __TYPE-MIGRATION__ sda: gpio.Pin. Deprecated. Provide an integer instead.
  // __TYPE-MIGRATION__ sda: int
  // __TYPE-MIGRATION__ scl: gpio.Pin. Deprecated. Provide an integer instead.
  // __TYPE-MIGRATION__ scl: int
  constructor
      --sda/any
      --scl/any
      --frequency/int=DEFAULT_FREQUENCY
      --sda-pullup/bool:
    return Bus --sda=sda --scl=scl --frequency=frequency --pull-up=sda-pullup

  /**
  Deprecated. Use $(constructor --sda --scl --pull-up) instead.

  The $sda-pullup and $scl-pullup flags are not fully supported anymore. If
    either is true, then both are pulled up.
  */
  // __TYPE-MIGRATION__ sda: gpio.Pin. Deprecated. Provide an integer instead.
  // __TYPE-MIGRATION__ sda: int
  // __TYPE-MIGRATION__ scl: gpio.Pin. Deprecated. Provide an integer instead.
  // __TYPE-MIGRATION__ scl: int
  constructor
      --sda/any
      --scl/any
      --frequency/int=DEFAULT_FREQUENCY
      --sda-pullup/bool=false
      --scl-pullup/bool:
    return Bus --sda=sda --scl=scl --frequency=frequency --pull-up=(sda-pullup or scl-pullup)

  /**
  Constructs an I2C bus on the $sda (data) and the $scl (clock) pins.

  The $sda and $scl are GPIO numbers. The bus reserves the pins and releases
    them again when the bus is closed.

  The $frequency specifies the default frequency for devices that are
    created with $device. Individual devices can have their frequency
    overwritten.

  If $pull-up is true, then the SDA and SCL pins are pulled up.
  The EPS32s pullups are *not* strong enough for high-speed I2C communication.
    Use external pull-up resistors if you need to communicate at high speeds.
    Many i2c modules have integrated built-in pull-up resistors, so this is typically not
    necessary.

  Passing a $gpio.Pin as $sda or $scl is deprecated; provide the integer GPIO
    number instead. The $gpio.Pin form will be removed in a future release.
  */
  // __TYPE-MIGRATION__ sda: gpio.Pin. Deprecated. Provide an integer instead.
  // __TYPE-MIGRATION__ sda: int
  // __TYPE-MIGRATION__ scl: gpio.Pin. Deprecated. Provide an integer instead.
  // __TYPE-MIGRATION__ scl: int
  constructor
      --sda/any
      --scl/any
      --frequency/int=DEFAULT-FREQUENCY
      --pull-up/bool=false:
    frequency_ = frequency
    // First, so that somebody closes the bus if there isn't enough memory for the
    // steps after its creation. The 'finally' below often fails then, too.
    resource_ = create-with-finalizer_ this (:: close):
      i2c-bus-create_ resource-group_ (gpio.to-pin-num_ sda) (gpio.to-pin-num_ scl) pull-up
    try:
      state_ = ResourceState_ resource-group_ resource_
    finally:
      if not state_: close

  perform-controller-operation_ [start] [finish]:
    return mutex_.do:
      if not resource_ or closing_: throw "CLOSED"
      result := null
      finished := false
      try:
        state_.clear-state CONTROLLER-DONE-STATE_
        start.call
        state_.wait-for-state CONTROLLER-DONE-STATE_
        // When the bus is closed, the wait ends without a result.
        if closing_: throw "CLOSED"
        result = finish.call
        finished = true
      finally:
        if not finished:
          critical-do --no-respect-deadline:
            // This is a no-op if start failed or finish already released the
            // operation. Otherwise it synchronously retires the native
            // transaction before releasing its buffers.
            i2c-bus-abort-controller-operation_ resource_
            // A completion that raced with the deadline must not satisfy the
            // next controller operation.
            state_.clear-state CONTROLLER-DONE-STATE_
      return result

  /**
  Scans all valid addresses.

  Returns the set of addresses that responded.

  Some addresses are reserved and are not scanned. See
    https://www.i2c-bus.org/addressing/.

  Probes use the standard-mode 100kHz clock rate.

  Waits at most $timeout-ms for a response on each address. If the bus is very
    slow, increase the timeout.
  */
  scan --timeout-ms/int=100 -> Set:
    if timeout-ms <= 0: throw "INVALID_ARGUMENT"
    result := {}
    for i := 0x08; i < 0x78; i++:
      if test i --timeout-ms=timeout-ms: result.add i
    return result

  /**
  Tests if the $address responds.

  The probe uses the standard-mode 100kHz clock rate.

  Waits at most $timeout-ms for a response. If the bus is very slow, increase
    the timeout.
  */
  test address --timeout-ms/int=100 -> bool:
    if not 0 <= address <= 0x7f: throw "INVALID_ARGUMENT"
    if timeout-ms <= 0: throw "INVALID_ARGUMENT"
    result := false
    error := catch --unwind=(: it != DEADLINE-EXCEEDED-ERROR):
      result = with-timeout --ms=timeout-ms:
        perform-controller-operation_
            (: i2c-bus-probe_ resource_ address timeout-ms)
            (: i2c-bus-probe-finish_ resource_)
    if error:
      // An earlier caller deadline is automatically rethrown by 'catch'. A
      // deadline caught here was installed for this probe and is equivalent
      // to the driver's hardware timeout.
      return false
    return result

  /**
  Closes this I2C bus.

  Releases the resources associated with this bus.

  Aborts an operation that is running in another task. It then throws "CLOSED".
  */
  close -> none:
    if not resource_: return
    // An operation on a bus that is stuck never ends. Wake the task that waits for it.
    // It aborts the operation and releases the mutex.
    closing_ = true
    critical-do --no-respect-deadline:
      if state_: state_.dispose
    // Taking the mutex would throw in a canceled task, or when another task uses the
    // peripheral and the deadline has expired. Nobody would close it then.
    critical-close-do_: close-locked_

  close-locked_ -> none:
    mutex_.do:
      critical-do --no-respect-deadline:
        if not resource_: return
        devices := devices_.values
        devices.do: it.close-native_
        devices_.clear
        if state_: state_.dispose
        i2c-bus-close_ resource_
        resource_ = null
        remove-finalizer this

  /**
  Creates the device connected on the $i2c-address.

  $address-bit-size selects a 7-bit or 10-bit address.

  $timeout-us is the maximum SCL clock-stretching interval tolerated by the
    controller. If omitted or null, the platform default is used: 100 ms on
    ESP32, and no hardware timeout on EC618. EC618 does not support a custom
    clock-stretching timeout and rejects a non-null $timeout-us with
    `UNIMPLEMENTED`. Zephyr also rejects a custom timeout. Its Nordic driver
    uses a build-time timeout of 500 ms per message in the default firmware.
    Use `with-timeout` to bound the wait for the whole operation. On Zephyr,
    cancellation still waits for the worker to retire the transfer before
    freeing the buffers.

  If $disable-ack-check is true, missing acknowledgements do not fail write
    transactions.

  It is an error to connect a device on an address already in use.
    A device can be released with $Device.close.
  */
  device i2c-address/int -> Device
      --frequency/int
      --address-bit-size/int=7
      --timeout-us/int?=null
      --disable-ack-check/bool=false:
    if address-bit-size != 7 and address-bit-size != 10: throw "INVALID_ARGUMENT"
    if frequency <= 0: throw "INVALID_ARGUMENT"
    if timeout-us != null and timeout-us <= 0: throw "INVALID_ARGUMENT"
    limit := (1 << address-bit-size) - 1
    if not 0 <= i2c-address <= limit: throw "INVALID_ARGUMENT"
    return mutex_.do:
      if not resource_ or closing_: throw "CLOSED"
      key := device-key_ i2c-address address-bit-size
      if devices_.contains key: throw "Device already connected"
      device := Device.init_ this i2c-address address-bit-size frequency (timeout-us or 0) disable-ack-check key
      registered := false
      try:
        devices_[key] = device
        registered = true
      finally:
        if not registered:
          critical-do --no-respect-deadline: device.close-native_
      return device


  /**
  Variant of $(device i2c-address --frequency --address-bit-size) that uses the
    default frequency given to the bus at construction.
  */
  device i2c-address/int -> Device
      --address-bit-size/int=7
      --timeout-us/int?=null
      --disable-ack-check/bool=false:
    return device i2c-address
        --frequency=frequency_
        --address-bit-size=address-bit-size
        --timeout-us=timeout-us
        --disable-ack-check=disable-ack-check

  device-key_ address/int address-bit-size/int -> int:
    return address | (address-bit-size == 10 ? 1 << 10 : 0)

/**
Device connected using the I2C bus.

A device is connected on a specific I2C address that can be found in the data
  sheet of the device.

# Errors
Controller operations throw `I2C_NACK` when acknowledgement checking fails and
  `I2C_TIMEOUT` when the configured clock-stretching timeout is exceeded.
*/
class Device implements serial.Device:
  /** I2C address of the device. */
  address/int ::= ?
  /** Number of address bits, either 7 or 10. */
  address-bit-size/int ::= ?

  bus_/Bus? := ?
  resource_ := null
  registers_/Registers? := null
  key_/int ::= ?

  constructor.init_
      .bus_/Bus
      .address
      .address-bit-size
      frequency/int
      timeout-us/int
      disable-ack-check/bool
      .key_:
    // First, so that somebody closes the device if there isn't enough memory for it.
    resource_ = create-with-finalizer_ this (:: close):
      i2c-device-create_ bus_.resource_ address-bit-size address frequency timeout-us disable-ack-check

  check-controller-result_ result/int -> none:
    if result == CONTROLLER-RESULT-OK_: return
    if result == CONTROLLER-RESULT-NACK_: throw "I2C_NACK"
    if result == CONTROLLER-RESULT-TIMEOUT_: throw "I2C_TIMEOUT"
    throw "I2C_ERROR"

  /**
  See $serial.Device.registers.

  The $byte-size parameter specifies the size of the registers in bytes. For most
    I2C devices, this is 1, but 2 is common too. If the register size is greater than 1, then
    the $byte-order parameter specifies the byte order of the register address.

  Always returns the same object, unless the size of the registers changes or the register byte-order
    is not the same. The first allocation of the register cached; all subsequent *different* ones
    will create new objects.
  */
  registers --byte-size/int=1 --byte-order/io.ByteOrder=io.BIG-ENDIAN -> serial.Registers:
    if byte-size <= 0: throw "OUT_OF_RANGE"
    if not registers_:
      registers_= Registers.init_ this
          --byte-size=byte-size
          --byte-order=byte-order
    else if registers_.byte-size_ != byte-size or registers_.byte-order_ != byte-order:
      return Registers.init_ this
          --byte-size=byte-size
          --byte-order=byte-order
    return registers_

  with-failure-handling_ [block] [--on-failure]:
    e := catch:
      return block.call
    return on-failure.call e

  /**
  Writes the $bytes to the device.

  The $bytes data must not be empty.

  # Advanced
  The write operation is executed by sending:
  - a 'start',
  - the device's I2C address with the READ/WRITE bit set to WRITE. This is accomplished by
    shifting the I2C address by one and clearing the least-significant bit. The device must ack
  - the bytes.
  - the device must ack.
  - a 'stop'.
  */
  write bytes/ByteArray:
    if bytes.is-empty: throw "INVALID_ARGUMENT"
    bus := bus_
    if not bus: throw "CLOSED"
    result := bus.perform-controller-operation_
        (: i2c-device-transfer-start_ resource_ bytes 0)
        (: i2c-device-transfer-finish_ resource_ #[ ] 0)
    check-controller-result_ result

  /**
  Variant of $(write bytes).
  Calls the $failure block if the write fails.

  Deprecated. Use exception handling instead.
  */
  write bytes/ByteArray [failure]:
    with-failure-handling_ --on-failure=failure:
      write bytes

  /**
  Writes the $bytes to the device at the given $register.

  The $register value must satisfy 0 <= $register < 256.
  This is a convenience method and equivalent to prepending the $register byte to $bytes
    and then calling $(write bytes).
  */
  write-reg register/int bytes/ByteArray:
    if not 0 <= register < 256: throw "OUT_OF_RANGE"
    concatenated := ByteArray bytes.size + 1
    concatenated[0] = register
    concatenated.replace 1 bytes
    write concatenated

  /**
  Variant of $(write-reg register bytes).
  Calls the $failure block if the write fails.

  Deprecated. Use exception handling instead.
  */
  write-reg register/int bytes/ByteArray [failure]:
    with-failure-handling_ --on-failure=failure:
      write-reg register bytes

  /**
  Writes the $bytes to the device at the given $address.

  This is a convenience method and equivalent to prepending the $address bytes to $bytes
    and then calling $(write bytes).
  */
  write-address address/ByteArray bytes/ByteArray:
    concatenated := ByteArray address.size + bytes.size
    concatenated.replace 0 address
    concatenated.replace address.size bytes
    write concatenated

  /**
  Variant of $(write-address address bytes).
  Calls the $failure block if the write fails.

  Deprecated. Use exception handling instead.
  */
  write-address address/ByteArray bytes/ByteArray [failure]:
    with-failure-handling_ --on-failure=failure:
      write-address address bytes

  /**
  Reads $size bytes from the device.

  The $size must be positive.

  # Advanced
  The read operation is done as follows:
  - send a 'start',
  - send the device's I2C address with the READ/WRITE bit set to READ. This is accomplished by
    shifting the I2C address by one and setting the least-significant bit. The device must ack.
  - Read $size bytes, acking each byte except for the last, where receipt is confirmed with a 'nack'.
  - Finally, send a 'stop'.
  */
  read size/int -> ByteArray:
    result := ByteArray size
    read-into result size
    return result

  /**
  Variant of $(read size).

  Reads $size bytes into the given $buffer.
  */
  read-into buffer/ByteArray size/int=buffer.size -> none:
    if size < 0 or buffer.size < size: throw "OUT_OF_RANGE"
    if size == 0: throw "INVALID_ARGUMENT"
    bus := bus_
    if not bus: throw "CLOSED"
    result := bus.perform-controller-operation_
        (: i2c-device-transfer-start_ resource_ #[ ] size)
        (: i2c-device-transfer-finish_ resource_ buffer size)
    check-controller-result_ result

  /**
  Variant of $(read size).
  Calls the $failure block if the read fails.

  Deprecated. Use exception handling instead.
  */
  read size/int [failure] -> ByteArray:
    return with-failure-handling_ --on-failure=failure:
      read size

  /**
  Reads $size bytes from the given $register.

  The $register value must satisfy 0 <= $register < 256.
  Equivalent to calling $read-address with a byte array containing
    the register value.
  */
  read-reg register/int size/int -> ByteArray:
    if not 0 <= register < 256: throw "OUT_OF_RANGE"
    bytes := #[register]
    return write-read bytes size

  /**
  Variant of $(read-reg register size).
  Calls the $failure block if the read fails.

  Deprecated. Use exception handling instead.
  */
  read-reg register/int size/int [failure] -> ByteArray:
    return with-failure-handling_ --on-failure=failure:
      read-reg register size

  /**
  Reads $size bytes from the given $address.
  */
  read-address address/ByteArray size/int -> ByteArray:
    return write-read address size

  /**
  Variant of $(read-address address size).
  Calls the $failure block if the operation fails.

  Deprecated. Use exception handling instead.
  */
  read-address address/ByteArray size/int [failure] -> ByteArray:
    return with-failure-handling_ --on-failure=failure:
      read-address address size

  /**
  Writes the $tx-buffer to the device and reads $size bytes.

  The $tx-buffer must be nonempty and $size must be positive.

  # Advanced
  This operation is done as follows:
  - send a 'start',
  - send the device's I2C address with the READ/WRITE bit set to WRITE. This is accomplished by
    shifting the I2C address by one and clearing the least-significant bit. The device must ack.
  - send the tx-buffer, needing an 'ack' for each byte.
  - send another 'start'
  - send the device's I2C address with the READ/WRITE bit set to READ. This is accomplished by
    shifting the I2C address by one and setting the least-significant bit. The device must ack.
  - read $size bytes, sending an 'ack' for each byte except for the last, where
    receipt is confirmed with a 'nack'.
  - finally send a 'stop'.
  */
  write-read tx-buffer/io.Data size/int -> ByteArray:
    rx-buffer := ByteArray size
    write-read-into --tx-buffer=tx-buffer --rx-buffer=rx-buffer size
    return rx-buffer

  /**
  Variant of $(write-read tx-buffer size).
  Reads $size bytes into the given $rx-buffer.
  */
  write-read-into --tx-buffer/io.Data --rx-buffer/ByteArray size/int=rx-buffer.size -> none:
    if size < 0 or rx-buffer.size < size: throw "OUT_OF_RANGE"
    if size == 0 or tx-buffer.byte-size == 0: throw "INVALID_ARGUMENT"
    bus := bus_
    if not bus: throw "CLOSED"
    result := bus.perform-controller-operation_
        (: i2c-device-transfer-start_ resource_ tx-buffer size)
        (: i2c-device-transfer-finish_ resource_ rx-buffer size)
    check-controller-result_ result

  /** Closes this device and releases the I2C address. */
  close -> none:
    // Without a resource the constructor failed. Then the finalizer calls this method,
    // and must not wait for the bus.
    if not resource_: return
    bus := bus_
    if not bus: return
    // Taking the mutex would throw in a canceled task, or when another task uses the
    // peripheral and the deadline has expired. Nobody would close it then.
    critical-close-do_:
      bus.mutex_.do:
        critical-do --no-respect-deadline: close-native_

  close-native_ -> none:
    if not resource_: return
    // First, so that a second call can still do it if there isn't enough memory now.
    // If there wasn't enough memory for the entry, then a newer device might have it.
    if (bus_.devices_.get key_) == this: bus_.devices_.remove key_
    i2c-device-close_ resource_
    resource_ = null
    bus_ = null
    remove-finalizer this

/**
Registers for an I2C device.
*/
class Registers extends serial.Registers:
  device_/Device ::= ?

  /**
  Deprecated. Use $(Device.registers).
  */
  constructor .device_:

  constructor.init_ .device_ --byte-size/int --byte-order/io.ByteOrder:
    super --byte-size=byte-size --byte-order=byte-order

  /** See $super. */
  read-bytes reg/int count/int -> ByteArray:
    register-size := byte-size_
    if not 0 <= reg < (1 << (register-size * 8)): throw "OUT_OF_RANGE"
    address := ByteArray register-size
    byte-order_.put-uint address register-size 0 reg
    return device_.read-address address count

  /** See $super. */
  write-bytes reg/int bytes/ByteArray:
    register-size := byte-size_
    if not 0 <= reg < (1 << (register-size * 8)): throw "OUT_OF_RANGE"
    data := ByteArray bytes.size + register-size
    byte-order_.put-uint data register-size 0 reg
    data.replace register-size bytes
    device_.write data

  write-bytes_ bytes/ByteArray:
    device_.write bytes

resource-group_ ::= i2c-init_
target-resource-group_ ::= i2c-target-init_

i2c-init_:
  #primitive.i2c.init

i2c-target-init_:
  #primitive.i2c.target-init

i2c-target-create_
    group
    sda/int
    scl/int
    address-bit-size/int
    address/int
    send-buffer-size/int
    receive-buffer-size/int
    pull-up/bool
    allow-power-down/bool
    broadcast/bool
    default-response/ByteArray:
  #primitive.i2c.target-create

i2c-target-close_ group target:
  #primitive.i2c.target-close

i2c-target-receive_ target:
  #primitive.i2c.target-receive

i2c-target-write_ target bytes/ByteArray offset/int:
  #primitive.i2c.target-write

i2c-target-set-write-pending_ target pending/bool:
  #primitive.i2c.target-set-write-pending

i2c-target-set-handler-mode_ target enabled/bool:
  #primitive.i2c.target-set-handler-mode

i2c-target-take-request-count_ target:
  #primitive.i2c.target-take-request-count

i2c-target-dropped-receive-count_ target:
  #primitive.i2c.target-dropped-receive-count

i2c-register-target-create_
    group
    sda/int
    scl/int
    address-bit-size/int
    address/int
    register-count/int
    register-address-byte-size/int
    receive-buffer-size/int
    pull-up/bool
    allow-power-down/bool
    broadcast/bool:
  #primitive.i2c.register-target-create

i2c-register-target-close_ group target:
  #primitive.i2c.register-target-close

i2c-register-target-get_ target index/int:
  #primitive.i2c.register-target-get

i2c-register-target-set_ target index/int value/int:
  #primitive.i2c.register-target-set

i2c-register-target-read_ target index/int count/int:
  #primitive.i2c.register-target-read

i2c-register-target-write_ target index/int bytes/ByteArray:
  #primitive.i2c.register-target-write

i2c-register-target-dropped-write-count_ target:
  #primitive.i2c.register-target-dropped-write-count

i2c-bus-create_ resource-group sda scl pull-up:
  #primitive.i2c.bus-create

i2c-bus-close_ resource:
  #primitive.i2c.bus-close

i2c-bus-probe_ resource address/int timeout-ms/int:
  #primitive.i2c.bus-probe

i2c-bus-probe-finish_ resource:
  #primitive.i2c.bus-probe-finish

i2c-bus-abort-controller-operation_ resource:
  #primitive.i2c.bus-abort-controller-operation

i2c-device-create_ bus address-length/int address/int frequency/int timeout-us/int disable-ack-check/bool:
  #primitive.i2c.device-create

i2c-device-close_ device:
  #primitive.i2c.device-close

// A transfer has a write phase, a read phase, or both with a repeated START.
// Empty public operations are rejected before submitting native work.
i2c-device-transfer-start_ device tx-buffer/io.Data rx-size/int:
  #primitive.i2c.device-transfer-start:
    return io.primitive-redo-io-data_ it tx-buffer 0 tx-buffer.byte-size: | tx-bytes/ByteArray |
      i2c-device-transfer-start_ device tx-bytes rx-size

i2c-device-transfer-finish_ device rx-buffer/ByteArray size/int:
  #primitive.i2c.device-transfer-finish
