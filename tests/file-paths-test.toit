// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import host.directory
import host.file

main:
  dir := directory.mkdtemp "/tmp/file-paths-test"
  try:
    test-long-path dir
    test-rename dir
  finally:
    directory.rmdir --recursive dir

/**
Tests that a path that is too long is an error.

On Windows the program used whatever path was left in the buffer from an
  earlier call.
*/
test-long-path dir/string:
  path := "$dir/file.txt"
  file.write-contents --path=path "old"
  // Too long for Windows, but not for the other platforms, where the directory
  // doesn't exist.
  long-path := "$dir/$("0123456789/" * 30)file.txt"
  expect-throws: file.write-contents --path=long-path "new"
  expect-equals "old" (file.read-contents path).to-string
  expect-throws: file.delete long-path
  expect (file.is-file path)
  file.delete path

test-rename dir/string:
  from := "$dir/from.txt"
  to := "$dir/to.txt"
  file.write-contents --path=from "new"
  file.write-contents --path=to "old"
  // Replaces the existing file.
  file.rename from to
  expect-not (file.is-file from)
  expect-equals "new" (file.read-contents to).to-string

  expect-throw "FILE_NOT_FOUND": file.rename from to
  expect-equals "new" (file.read-contents to).to-string
  file.delete to

expect-throws [block]:
  expect-not-null (catch: block.call)
