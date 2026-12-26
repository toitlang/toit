// Copyright (C) 2026 Toitware ApS.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import host.directory
import host.file
import host.pipe
import system show platform PLATFORM-FREERTOS PLATFORM-WINDOWS

main:
  // Windows has its own implementation of the file primitives.
  if platform == PLATFORM-FREERTOS or platform == PLATFORM-WINDOWS: return

  tmp-dir := directory.mkdtemp "/tmp/current-directory-test-"
  try:
    file.write-contents "foo" --path="$tmp-dir/file"
    file.link --source="$tmp-dir/link" --target="file"

    // A new process hasn't used its current directory yet.
    spawn:: test-readlink-first
    test-update-time tmp-dir
    test-not-inherited tmp-dir
  finally:
    directory.rmdir --recursive --force tmp-dir

/**
Reads a link as the first file operation of the process.
The error must be about the link, and not about the current directory.
*/
test-readlink-first:
  exception := catch: file.readlink "no-such-link"
  expect-equals "FILE_NOT_FOUND" exception

/** Relative paths are relative to the directory given to `chdir`. */
test-update-time tmp-dir/string:
  directory.chdir tmp-dir
  time := Time.epoch --s=1234
  file.update-time "file" --access=time --modification=time
  expect-equals time (file.stat "$tmp-dir/file")[file.ST-MTIME]
  expect-equals "file" (file.readlink "link")

/** Child processes must not inherit the descriptor of the directory. */
test-not-inherited tmp-dir/string:
  directory.chdir tmp-dir
  output := pipe.backticks "sh" "-c" "ls -l /dev/fd/"
  expect-not (output.contains tmp-dir)
