// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by the LGPL-2.1 license in LICENSE.

import host.file
import host.pipe
import io
import system

/**
Opens a Linux serial device without flow control.

The child owns the descriptor and exposes cancellable streams for binary serial
  input and output. Pass an identified persistent serial device path.
*/
class HostSerial:
  process_/pipe.Process
  input_/pipe.Stream
  output_/pipe.Stream
  closed_ := false

  constructor port/string --baud/int=115200:
    if system.platform != system.PLATFORM-LINUX: throw "Serial console requires Linux"
    if baud <= 0: throw "Serial speed must be positive"
    if not port.starts-with "/" or port.contains "\"" or port.contains "\\":
      throw "Expected an absolute serial device path: $port"
    info := file.stat port
    if not info or info[file.ST-TYPE] != file.CHARACTER-DEVICE:
      throw "Expected a serial character device: $port"
    // Lock the descriptor, then lower DTR and RTS (Linux TIOCMBIC).
    // Set both rates explicitly. The shorthand can leave the input at its old rate.
    address := "OPEN:\"$port\",noctty,cfmakeraw,ispeed=$baud,ospeed=$baud,clocal=1,crtscts=0,hupcl=0,flock-nb=1,ioctl-intp=0x5417:6"
    process_ = pipe.fork "socat" ["socat", "-", address] --create-stdin --create-stdout
    input_ = process_.stdout
    output_ = process_.stdin

  /** Reads one line, with the trailing newline removed. */
  read-line -> string?:
    return input_.in.read-line

  /** Discards bytes received before the next exchange. */
  discard-input -> none:
    exception := catch:
      with-timeout --ms=20:
        while input_.in.read: null
        throw "Serial device disconnected"
    if exception and exception != DEADLINE-EXCEEDED-ERROR: throw exception

  /** Writes binary or textual data to the serial port. */
  write data/io.Data -> none:
    with-timeout --ms=5_000: output_.out.write data

  /** Closes both pipes and releases the serial port. */
  close -> none:
    if closed_: return
    closed_ = true
    critical-do --no-respect-deadline:
      try:
        output_.close
        input_.close
      finally:
        catch: process_.kill
        exception := catch:
          with-timeout --ms=1_000: process_.wait
        if exception:
          catch: process_.kill --hard
          process_.wait
