// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import host.directory
import host.file

// The flags for opening files must have the same meaning on all platforms.

main:
  dir := directory.mkdtemp "/tmp/test-"
  try:
    test "$dir/file"
  finally:
    directory.rmdir --recursive dir

test path/string:
  expect-not-null (catch: write path file.WRONLY "x")

  // Creates the file if it doesn't exist.
  write path (file.WRONLY | file.CREAT) "hello"
  expect-equals "hello" (read path)

  // Leaves the content of an existing file.
  write path (file.WRONLY | file.CREAT) "J"
  expect-equals "Jello" (read path)

  write path (file.WRONLY | file.APPEND) " world"
  expect-equals "Jello world" (read path)

  write path (file.WRONLY | file.APPEND | file.CREAT) "!"
  expect-equals "Jello world!" (read path)

  write path (file.WRONLY | file.TRUNC) "new"
  expect-equals "new" (read path)

  write path (file.WRONLY | file.CREAT | file.TRUNC) "x"
  expect-equals "x" (read path)

  write "$(path)-2" (file.WRONLY | file.APPEND | file.CREAT) "created"
  expect-equals "created" (read "$(path)-2")

write path/string flags/int content/string:
  stream := file.Stream path flags 0b110_000_000
  try:
    stream.out.write content
  finally:
    stream.close

read path/string -> string:
  return (file.read-contents path).to-string
