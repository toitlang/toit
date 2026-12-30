// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import host.directory
import host.file
import host.pipe
import system

// Files that aren't regular files are rejected. Opening a FIFO must not block
// the program until another program opens the other end.

main:
  if system.platform == system.PLATFORM-WINDOWS: return

  dir := directory.mkdtemp "/tmp/test-"
  try:
    path := "$dir/fifo"
    pipe.run-program ["mkfifo", path]
    expect-invalid: file.Stream.for-read path
    expect-invalid: file.Stream.for-write path

    // Regular files still work.
    regular := "$dir/file"
    file.write-contents "hello" --path=regular
    expect-equals "hello" (file.read-contents regular).to-string
  finally:
    directory.rmdir --recursive dir

expect-invalid [block]:
  exception := catch block
  expect (exception.starts-with "INVALID_ARGUMENT")
