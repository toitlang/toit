// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import host.directory
import host.file
import host.pipe
import monitor
import uart

/**
Tests that closing a port ends the operations of other tasks, even if the
  port is busy.
*/

main:
  tmp-dir := directory.mkdtemp "/tmp/uart_close_test"
  try:
    with-socat tmp-dir: | tty0 tty1 |
      10.repeat: test-read tty0 tty1
      10.repeat: test-write tty0 tty1
  finally:
    directory.rmdir --recursive tmp-dir

with-socat tmp-dir/string [block]:
  tty0 := "$tmp-dir/tty0"
  tty1 := "$tmp-dir/tty1"
  process := pipe.fork --use-path "socat" [
    "socat",
    "pty,raw,echo=0,link=$tty0",
    "pty,raw,echo=0,link=$tty1",
  ]
  try:
    with-timeout --ms=10_000:
      while not (file.stat tty0) or not (file.stat tty1): sleep --ms=10
    block.call tty0 tty1
  finally:
    pipe.kill_ process.pid 15
    process.wait

/** A task reads all the time, while the port is closed. */
test-read tty0/string tty1/string:
  port := uart.Port tty0 --baud-rate=115200
  sender := uart.Port tty1 --baud-rate=115200
  started := monitor.Latch
  done := monitor.Latch
  sending-done := monitor.Latch
  sending := task::
    data := ByteArray 200: it
    try:
      while true: sender.out.write data
    finally:
      critical-do: sending-done.set true
  task::
    error := catch --trace:
      while data := port.in.read: if not started.has-value: started.set true
    done.set (error or "null")
  with-timeout --ms=10_000:
    started.get
    sleep --ms=5
    port.close
    expect-equals "null" done.get
    sending.cancel
    sending-done.get
  sender.close

/** A task writes all the time, while the port is closed. */
test-write tty0/string tty1/string:
  port := uart.Port tty0 --baud-rate=115200
  receiver := uart.Port tty1 --baud-rate=115200
  started := monitor.Latch
  done := monitor.Latch
  task::
    while receiver.in.read: null
  task::
    data := ByteArray 200: it
    error := catch:
      while true:
        port.out.write data
        if not started.has-value: started.set true
    done.set error
  with-timeout --ms=10_000:
    started.get
    sleep --ms=5
    port.close
    // The port and its writer can both notice that they are closed.
    expect (["CLOSED", "WRITER_CLOSED"].contains done.get)
  receiver.close
