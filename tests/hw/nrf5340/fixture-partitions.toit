// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license in tests/LICENSE.

import host.file
import io show LITTLE-ENDIAN

import ....tools.firmware.nrf-deploy show read-words
import ....tools.firmware.nrf-flash show FlashGeometry
import ....tools.firmware.nrf-openocd show Debugger OpenOcd

PARTITION-SPEED ::= 250

backup-partitions openocd/OpenOcd geometry/FlashGeometry directory/string label/string
    --adapter-speed/int=PARTITION-SPEED -> List:
  if geometry.storage-size == 0: throw "Fixture firmware has no storage layout"
  return openocd.with-debugger "$directory/$(label)-swd.log": |debug/Debugger|
    debug.call "adapter speed $adapter-speed"
    debug.call "nrf53.cpuapp arp_poll"
    state := debug.call "nrf53.cpuapp curstate"
    if state != "halted" and state != "running": throw "Cannot determine target state: $state"
    debug.call "halt; wait_halt 2000"
    try:
      settings := read-partition_ debug geometry.settings-address geometry.settings-size
      storage := read-partition_ debug geometry.storage-address geometry.storage-size
      file.write-contents settings --path="$directory/$(label)-settings.bin"
      file.write-contents storage --path="$directory/$(label)-storage.bin"
      [settings, storage]
    finally:
      if state == "running" and debug.healthy: debug.call "resume"

// Short paced reads avoid saturating the fixture's FTDI queue.
read-partition_ debug/Debugger base/int size/int -> ByteArray:
  data := ByteArray size
  (size / 64).repeat: |i/int|
    offset := i * 64
    words := read-words debug (base + offset) 16
    16.repeat: |index/int| LITTLE-ENDIAN.put-uint32 data (offset + 4 * index) words[index]
    sleep --ms=2
  return data
