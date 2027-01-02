// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import host.directory
import host.file

/**
Tests that the times of files that are in use, or read-only, can be changed.
*/
main:
  dir := directory.mkdtemp "/tmp/file-update-time-test-"
  try:
    path := "$dir/file.txt"
    file.write-contents --path=path "content"
    test path 1_000_000_000

    stream := file.Stream.for-read path
    test path 1_100_000_000
    stream.close

    mode := (file.stat path)[file.ST-MODE]
    // The same value makes the file read-only on all platforms: on Windows it's
    // the read-only attribute, and on the others nobody has the right to write.
    file.chmod path 1
    test path 1_200_000_000
    file.chmod path mode

    test dir 1_300_000_000
  finally:
    directory.rmdir --recursive dir

test path/string seconds/int:
  time := Time.epoch --s=seconds
  file.update-time path --modification=time
  expect-equals time (file.stat path)[file.ST-MTIME]
