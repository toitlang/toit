// Copyright (C) 2021 Toitware ApS. All rights reserved.
// Use of this source code is governed by an MIT-style license that can be
// found in the lib/LICENSE file.

import gpio
import io
import monitor show ResourceState_
import reader
import writer  // For toitdocs.

class StopBits:
  value_ /int

  constructor.private_ value:
    value_ = value

/**
Support for Universal asynchronous receiver-transmitter (UART).

UART features asynchronous communication with an external device on two data
  pins and two optional flow-control pins. Commonly they are called "serial ports".
*/

/**
The UART port exposes the hardware features for communicating with an external
  peripheral using asynchronous communication.
*/
class Port extends Object with io.InMixin implements reader.Reader:
  static STOP-BITS-1   ::= StopBits.private_ 1
  static STOP-BITS-1-5 ::= StopBits.private_ 2
  static STOP-BITS-2   ::= StopBits.private_ 3

  static PARITY-DISABLED ::= 1
  static PARITY-EVEN     ::= 2
  static PARITY-ODD      ::= 3

  /** Normal UART mode. */
  static MODE-UART ::= 0
  /** Uses the RTS pin to reserve the RS485 line when sending. */
  static MODE-RS485-HALF-DUPLEX ::= 1
  /** IRDA UART mode. */
  static MODE-IRDA ::= 2

  uart_ := null
  state_/ResourceState_? := null

  out_/UartWriter? := null

  /**
  Constructs a UART port using the given $tx for transmission and $rx
    for read.

  The pins use the given $baud-rate. The baud rate must match the baud
    rate of the device.

  The $rts and $cts pins are optional flow-control pins. The host can signal
    on $rts that whether it is ready to receive data. The peripheral can
    signal the host on $cts whether it is ready to receive data.

  The $data-bits, $parity, and $stop-bits define the data framing of the UART
    messages.

  The $mode parameter must be one of:
  - $MODE-UART (default)
  - $MODE-RS485-HALF-DUPLEX: uses the $rts pin to reserve the RS485 line when sending.
    Disables flow control, and $cts must be null.
  - $MODE-IRDA

  Some pins are preferred (more efficient) for use as UART pins on the ESP 32:

  tx = 17, rx = 16 rts = 7 and cts = 8

  (Note that pins 16 and 17 are used for PSRAM on some modules, so they cannot
   be used for UART0.)

  Setting a $high-priority increases the interrupt priority to level 3 on the ESP32.
    If you do not specify true or false for this argument, the high priority is
    automatically selected for baud rates of 460800 or above.  (To avoid system
    hangs, the maximum priority on the ESP32C3 is limited to level 2.)

  For regular priority, the buffer sizes are set to 256 bytes for tx, 768 for
    rx, and can be doubled with `--large-buffers`.

  For high priority, the buffer sizes are set to 4096 bytes for tx, 4096 for rx,
    and can be halved with `--no-large-buffers`.

  These are the software buffers, which are used by the interrupt to refill the
    hardware FIFO.  The hardware FIFO is 128 bytes for tx and 128 bytes for rx.

  The ESP32 has hardware support for up to two UART ports (the third one is
    normally already taken for the USB connection/debugging console.

  The $tx, $rx, $rts, and $cts are GPIO numbers. The port reserves the pins and
    releases them again when the port is closed. At least one of $tx and $rx
    must be given.

  Passing a $gpio.Pin is deprecated; provide the integer GPIO number instead.
    The $gpio.Pin form will be removed in a future release.

  On the EC618, UART pins have fixed controller-specific mappings and not all
    options are supported. Use the helpers in the `ec618` library; their
    documentation lists the available mappings and platform restrictions.
  */
  // __TYPE-MIGRATION__ tx: gpio.Pin. Deprecated. Provide an integer instead.
  // __TYPE-MIGRATION__ tx: int?
  // __TYPE-MIGRATION__ rx: gpio.Pin. Deprecated. Provide an integer instead.
  // __TYPE-MIGRATION__ rx: int?
  // __TYPE-MIGRATION__ rts: gpio.Pin. Deprecated. Provide an integer instead.
  // __TYPE-MIGRATION__ rts: int?
  // __TYPE-MIGRATION__ cts: gpio.Pin. Deprecated. Provide an integer instead.
  // __TYPE-MIGRATION__ cts: int?
  constructor
      --tx/any=null --rx/any=null --rts/any=null --cts/any=null
      --baud-rate/int --data-bits/int=8 --stop-bits/StopBits=STOP-BITS-1
      --invert-tx/bool=false --invert-rx/bool=false
      --parity/int=PARITY-DISABLED
      --mode/int=MODE-UART
      --high-priority/bool?=null
      --large-buffers/bool?=null:
    if (not tx) and (not rx): throw "INVALID_ARGUMENT"
    if mode == MODE-RS485-HALF-DUPLEX and cts: throw "INVALID_ARGUMENT"
    if not MODE-UART <= mode <= MODE-IRDA: throw "INVALID_ARGUMENT"

    tx-flags := (invert-tx ? 1 : 0) + (invert-rx ? 2 : 0)
    if high-priority == null: high-priority = baud-rate >= 460800
    if high-priority:
      tx-flags |= 8
    if large-buffers == null: large-buffers = high-priority
    if large-buffers:
      tx-flags |= 16
    uart_ = create-with-finalizer_ this (:: close):
      uart-create_
          resource-group_
          gpio.to-pin-num_ tx
          gpio.to-pin-num_ rx
          gpio.to-pin-num_ rts
          gpio.to-pin-num_ cts
          baud-rate
          data-bits
          stop-bits.value_
          parity
          tx-flags
          mode
    create-state_

  /**
  Constructs a UART port for the console UART.

  The console UART is the UART the system uses for logging and for the
    output of $print. Opening it gives access to the data that is received
    on that UART, which the system otherwise discards. This makes it
    possible for a program to take input from the same serial connection
    that shows its output.

  The port keeps the configuration (such as the baud rate) that the console
    was set up with during boot. System output is unaffected by opening the
    port: it continues to be written directly to the console. Data written
    to this port may thus interleave with system output.

  Changing this port's baud rate also changes the baud rate used for system
    output.

  Use $large-buffers to increase the receive buffer from 768 bytes to
    4096 bytes.

  Only one console port can be open at a time.

  Only supported on ESP32 variants, and only if the console is on a UART
    (the default). Throws "UNSUPPORTED" otherwise.
  */
  constructor.console --large-buffers/bool=false:
    rx-buffer-size := large-buffers ? 4096 : 768
    tx-buffer-size := 1024
    uart_ = create-with-finalizer_ this (:: close):
      uart-create-console_ resource-group_ rx-buffer-size tx-buffer-size
    create-state_

  /**
  Constructs a UART port using a $device path.

  This constructor does not work on embedded devices, such as the ESP32.

  On some platforms the $baud-rate must match one that is supported by the operating system. See $Port.baud-rate=.
  */
  constructor device/string
      --baud-rate/int
      --data-bits/int=8
      --stop-bits/StopBits=STOP-BITS-1
      --parity/int=PARITY-DISABLED:
    return HostPort device --baud-rate=baud-rate --data-bits=data-bits --stop-bits=stop-bits --parity=parity

  constructor.host-port_ device/string
      --baud-rate/int
      --data-bits/int=8
      --stop-bits/StopBits=STOP-BITS-1
      --parity/int=PARITY-DISABLED:
    group := resource-group_
    uart_ = create-with-finalizer_ this (:: close):
      uart-create-path_ group device baud-rate data-bits stop-bits.value_ parity
    create-state_

  /**
  Creates the state for the native port. Closes this port if that fails.

  If there isn't enough memory, then closing it often fails, too. Then the finalizer does it
    later. That's why it is added before the native port is created.
  */
  create-state_ -> none:
    try:
      state_ = ResourceState_ resource-group_ uart_
    finally:
      if not state_: close

  out -> UartWriter:
    if not out_: out_ = UartWriter.private_ this
    return out_

  /**
  Sets the baud rate to the given $new-rate.

  The receiver should be ready to read and write data at the specified
    baud rate.

  Some platforms only support a fixed set of baud rates. For example, on Linux only the
    following baud rates are supported: 50, 75, 110, 134, 150, 200, 300, 600, 1200,
    1800, 2400, 4800, 9600, 19200, 38400, 57600, 115200, 230400, 460800, 576000, 921600,
    1152000, 1500000, 2000000, 2500000, 3000000, 3500000, 4000000.

  On macOS the baud rate can be set to arbitrary values.
  */
  baud-rate= new-rate/int:
    uart-set-baud-rate_ uart_ new-rate

  /** The current baud rate. */
  baud-rate -> int:
    return uart-get-baud-rate_ uart_

  /**
  Closes this UART port and releases all associated resources.
  */
  close:
    if not uart_: return
    mark-reader-closed_
    if out_: out_.mark-closed_
    critical-do:
      if state_: state_.dispose
      uart-close_ resource-group_ uart_
      uart_ = null
      remove-finalizer this

  /**
  Writes data to the Port.

  If $break-length is greater than 0, an additional break signal is added after
    the data is written. The duration of the break signal is bit-duration * $break-length,
    where bit-duration is the duration it takes to write one bit at the current baud rate.

  If not all bytes could be written without blocking, this will be indicated by
    the return value.  In this case the break is not written even if requested.
    The easiest way to handle this by using the $writer.Writer class.  Alternatively,
    something like the following could be used.

  ```
  for position := 0; position < data.byte-size; null:
    position += my-uart.write (data.byte-slice position data.byte-size)
  ```

  If $wait is true, the method blocks until all bytes that were written have been emitted to the
    physical pins. This is equivalent to calling $flush. Otherwise, returns as soon as the data is
    buffered.

  Returns the number of bytes written.

  Deprecated. Use $out instead.
  */
  write data/io.Data from/int=0 to/int=data.byte-size --break-length=0 --wait=false -> int:
    size := to - from
    while from < to:
      written := try-write_ data from to --break-length=break-length
      from += written
      if written == 0: wait-for-more-room_

    if wait: flush_

    return size

  /**
  Reads data from the port.

  This method blocks until data is available.

  Returns null if closed.

  Deprecated. Use $in instead.
  */
  read -> ByteArray?:
    return read_

  read_ -> ByteArray?:
    while true:
      state_.clear-state READ-STATE_ | ERROR-STATE_
      // Check after the call to 'clear-state', since it can yield to a task that
      // closes the port.
      if not uart_: return null
      data := uart-read_ uart_
      if data and data.size > 0: return data
      state_.wait-for-state READ-STATE_ | ERROR-STATE_

  /**
  Flushes the output buffer, waiting until all written data has been transmitted.

  Often, one can just use the `--wait` flag of the $write function instead.

  Deprecated. Use $out instead.
  */
  flush -> none:
    flush_

  flush_ -> none:
    while true:
      state_.clear-state WRITE-STATE_ | ERROR-STATE_
      if not uart_: throw "CLOSED"
      flushed := uart-wait-tx_ uart_
      if flushed: return
      state_.wait-for-state WRITE-STATE_ | ERROR-STATE_

  try-write_ data/io.Data from/int=0 to/int=data.byte-size --break-length=0:
    state_.clear-state WRITE-STATE_ | ERROR-STATE_
    if not uart_: throw "CLOSED"
    return uart-write_ uart_ data from to break-length

  wait-for-more-room_ -> none:
    state_.wait-for-state WRITE-STATE_ | ERROR-STATE_

  /**
  Number of encountered errors.

  Typically, this number is incremented if received data wasn't processed in
    time, and the UART hardware has lost data.
  */
  errors -> int:
    return uart-errors_ uart_

  /**
  Waits for a break signal to be received.
  A break signal is a continuous low signal on the RX pin for a duration of at least one byte.

  Not supported on all platforms.
  */
  wait-for-break -> none:
    state_.clear-state BREAK-STATE_
    while true:
      if not uart_: throw "CLOSED"
      // Don't wait for errors. Nothing here clears their state, so after a parity
      // error or an overflow the wait would return immediately, again and again.
      state-bits := state_.wait-for-state BREAK-STATE_
      if (state-bits & BREAK-STATE_) != 0: return

/**
Extends the functionality of the UART Port on platforms that support configurable RS232 devices. It allows setting
  and reading control lines.
*/
class HostPort extends Port:
  /**
    See super class constructor.
  */
  constructor device/string
      --baud-rate/int
      --data-bits/int=8
      --stop-bits/StopBits=Port.STOP-BITS-1
      --parity/int=Port.PARITY-DISABLED:
    super.host-port_ device --baud-rate=baud-rate --data-bits=data-bits --stop-bits=stop-bits --parity=parity

  static CONTROL-FLAG-LE  ::= 1 << 0            /* line enable */
  static CONTROL-FLAG-DTR ::= 1 << 1            /* data terminal ready */
  static CONTROL-FLAG-RTS ::= 1 << 2            /* request to send */
  static CONTROL-FLAG-ST  ::= 1 << 3            /* secondary transmit */
  static CONTROL-FLAG-SR  ::= 1 << 4            /* secondary receive */
  static CONTROL-FLAG-CTS ::= 1 << 5            /* clear to send */
  static CONTROL-FLAG-CAR ::= 1 << 6            /* carrier detect */
  static CONTROL-FLAG-RNG ::= 1 << 7            /* ring */
  static CONTROL-FLAG-DSR ::= 1 << 8            /* data set ready */

  /**
  Read the value of the given control $flag. $flag must be one of the CONTROL_ constants.

  Returns the state of the $flag
  */
  read-control-flag flag/int -> bool:
    return (uart-get-control-flags_ uart_) & flag != 0

  /**
  Read the value of all the control flags. Each bit in the returned value corresponds to the bit position indicated
  by the CONTROL_ constants.
  */
  read-control-flags -> int:
    return uart-get-control-flags_ uart_

  /**
  Sets the $state of a control $flag. $flag must be one of the CONTROL_ constants.
  */
  set-control-flag flag/int state/bool:
    flags := uart-get-control-flags_ uart_
    if state:
      flags |= flag
    else:
      flags &= ~flag
    uart-set-control-flags_ uart_ flags

  /**
  Sets all control $flags to the specified value. Each bit in the $flags corresponds to one of the CONTROL_ constants.
  */
  set-control-flags flags/int:
    uart-set-control-flags_ uart_ flags

class UartWriter extends io.Writer:
  port_/Port

  constructor.private_ .port_:

  /**
  Writes data to the $Port.

  If $break-length is greater than 0, an additional break signal is added after
    the data is written. The duration of the break signal is bit-duration * $break-length,
    where bit-duration is the duration it takes to write one bit at the current baud rate.

  If not all bytes could be written without blocking, this will be indicated by
    the return value.  In this case the break is not written even if requested.
    The easiest way to handle this by using the $writer.Writer class.  Alternatively,
    something like the following could be used.

  ```
  for position := 0; position < data.byte-size; null:
    position += my-uart.write (data.byte-slice position data.byte-size)
  ```

  If $flush is true, the method blocks until all bytes that were written have been emitted to the
    physical pins. This is equivalent to calling $flush. Otherwise, returns as soon as the data is
    buffered.

  Returns the number of bytes written.
  */
  write data/io.Data from/int=0 to/int=data.byte-size --break-length/int=0 --flush/bool=false -> int:
    data-size := to - from
    while not is-closed_:
      written := try-write data from to --break-length=break-length
      from += written
      if from >= to:
        if flush: this.flush
        return data-size
      // Retry immediately while the port accepts bytes. It may have another
      // staging buffer available even though the first write was partial.
      if written == 0: wait-for-more-room_
    assert: is-closed_
    throw "WRITER_CLOSED"

  /**
  Tries to write the given $data to this writer.
  If the writer can't write all the data at once, it writes as much as possible.
  If the writer is closed while writing, throws, or returns the number of bytes written.
  Otherwise always returns the number of bytes written.

  If $break-length is greater than 0, an additional break signal is added after
    the data is written. The duration of the break signal is bit-duration * $break-length,
    where bit-duration is the duration it takes to write one bit at the current baud rate.

  If $flush is true and the complete requested slice is accepted, waits until
    those bytes have left the physical pins. A partial write does not flush:
    the caller still has bytes to enqueue, and draining between chunks would
    introduce an on-wire gap.
  */
  try-write data/io.Data from/int=0 to/int=data.byte-size --break-length/int=0 --flush/bool=false -> int:
    if is-closed_: throw "WRITER_CLOSED"
    result := port_.try-write_ data from to --break-length=break-length
    if flush and result == to - from: this.flush
    return result

  try-write_ data/io.Data from/int to/int --break-length/int=0 -> int:
    return port_.try-write_ data from to --break-length=break-length

  flush -> none:
    port_.flush_

  wait-for-more-room_ -> none:
    port_.wait-for-more-room_


resource-group_ ::= uart-init_

READ-STATE_  ::= 1 << 0
ERROR-STATE_ ::= 1 << 1
WRITE-STATE_ ::= 1 << 2
BREAK-STATE_ ::= 1 << 3

uart-init_:
  #primitive.uart.init

uart-create_ group tx rx rts cts baud-rate data-bits stop-bits parity tx-flags mode:
  #primitive.uart.create

uart-create-path_ resource-group device baud-rate data-bits stop-bits parity:
  #primitive.uart.create-path

uart-create-console_ resource-group rx-buffer-size tx-buffer-size:
  #primitive.uart.create-console

uart-set-baud-rate_ uart baud:
  #primitive.uart.set-baud-rate

uart-get-baud-rate_ uart:
  #primitive.uart.get-baud-rate

uart-close_ group uart:
  #primitive.uart.close

/**
Writes the $data to the uart.
Returns the amount of bytes that were written.
*/
uart-write_ uart data from to break-length:
  #primitive.uart.write:
    // The `uart-write_` function is allowed to consume less than the whole data slice.
    // We limit the chunk size to 256 bytes.
    return io.primitive-redo-io-data_ it data from (min to (from + 256)): | prefix/ByteArray |
      // Only send the break-length if the prefix is the whole thing.
      size := prefix.size
      prefix-break-length := size == to - from ? break-length : 0
      uart-write_ uart prefix 0 size prefix-break-length

uart-wait-tx_ uart:
  #primitive.uart.wait-tx

uart-read_ uart:
  #primitive.uart.read

uart-set-control-flags_ uart flags:
  #primitive.uart.set-control-flags

uart-get-control-flags_ uart:
  #primitive.uart.get-control-flags

uart-errors_ uart:
  #primitive.uart.errors
