// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

// An update of a flash bucket writes the new contents before it erases the old
// ones. If the power is lost in between, then later updates must still survive
// a restart.

import expect show *
import host.directory
import host.file
import host.os
import host.pipe
import system

PAGE-SIZE ::= 4096
// The programs of this test only use the start of the flash.
USED-PAGES ::= 16

// Marked as compiler test so we get the toit.run path.
main args:
  // The host VM only supports file-backed flash on systems with mmap.
  if system.platform == system.PLATFORM-WINDOWS: return

  toit-run := args[0]
  input := "tests/flash-bucket-power-loss-input.toit"
  tmp := os.env.get "TMPDIR" or "/tmp"
  dir := directory.mkdtemp "$tmp/flash-bucket-"
  try:
    snapshot := "$dir/input.snapshot"
    expect-equals 0 (pipe.run-program [toit-run, "-w", snapshot, input])
    flash := "$dir/flash"

    // Every call is a new process, and thus a restart of the device.
    run := : | arguments/List |
      process := pipe.fork
          --use-path
          --environment={"TOIT_FLASH_REGISTRY_FILE": flash}
          --create-stdout
          toit-run
          [toit-run, snapshot] + arguments
      output := process.stdout.in.read-all.to-string.trim
      expect-equals 0 (pipe.exit-code process.wait)
      output

    test-power-loss flash run
    file.delete flash
    test-remove flash run
    file.delete flash
    test-damaged flash run
  finally:
    directory.rmdir --recursive dir

test-power-loss flash/string [run]:
  expect-equals "value=1" (run.call ["set", "1"])
  before := read-pages flash
  expect-equals "value=2" (run.call ["set", "2"])
  restore-erased-pages flash before

  // The update to 2 was complete. Only the old contents were not erased yet.
  expect-equals "value=2" (run.call ["get"])
  4.repeat:
    value := "$(it + 3)"
    expect-equals "value=$value" (run.call ["set", value])
    expect-equals "value=$value" (run.call ["get"])

test-remove flash/string [run]:
  expect-equals "value=1" (run.call ["set", "1"])
  before := read-pages flash
  expect-equals "value=2" (run.call ["set", "2"])
  restore-erased-pages flash before

  expect-equals "value=null" (run.call ["remove"])
  expect-equals "value=null" (run.call ["get"])

/** A damaged bucket is empty, but can still be used. */
test-damaged flash/string [run]:
  // The offsets of the marker, and of the size of the first key.
  [0, 8].do: | content-offset/int |
    expect-equals "value=1" (run.call ["set", "1"])
    damage-bucket flash content-offset
    expect ((run.call ["get"]).ends-with "value=null")
    expect ((run.call ["set", "2"]).ends-with "value=2")
    expect-equals "value=2" (run.call ["get"])

/** Flips a bit in the contents of the only allocation. */
damage-bucket flash/string content-offset/int:
  HEADER-SIZE ::= 48
  pages := read-pages flash
  // Pages that were never used contain zeros.
  used := pages.filter: | page/ByteArray | page.any: it != 0xff and it != 0
  expect-equals 1 used.size
  // The highest bit of the 32-bit word.
  used[0][HEADER-SIZE + content-offset + 3] ^= 0x80
  stream := file.Stream.for-write flash
  try:
    pages.do: stream.out.write it
  finally:
    stream.close

read-pages flash/string -> List:
  stream := file.Stream.for-read flash
  try:
    return List USED-PAGES: stream.in.read-bytes PAGE-SIZE
  finally:
    stream.close

/** Restores the pages that have been erased since $before was read. */
restore-erased-pages flash/string before/List -> none:
  restored := 0
  after := read-pages flash
  pages := List USED-PAGES: | index/int |
    page := after[index]
    is-erased := page.every: it == 0xff
    if is-erased and before[index] != page:
      restored++
      page = before[index]
    page
  // Otherwise the test doesn't simulate anything.
  expect-equals 1 restored
  stream := file.Stream.for-write flash
  try:
    pages.do: stream.out.write it
  finally:
    stream.close
