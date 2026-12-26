// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import host.directory
import host.file
import system

/**
Tests that the target of an absolute symbolic link can be used as path.

Windows stores such a target in a different form.
*/
main:
  dir := directory.mkdtemp "/tmp/absolute-link-test-"
  try:
    target := directory.realpath dir
    target += "$(directory.SEPARATOR)target.txt"
    file.write-contents "content" --path=target

    link := "$dir/link"
    file.link --file --source=link --target=target
    expect-equals target (file.readlink link)
    expect-equals "content" (file.read-contents (file.readlink link)).to-string
  finally:
    directory.rmdir --recursive dir
