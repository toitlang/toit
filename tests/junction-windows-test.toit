// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import host.directory
import host.file
import host.pipe
import system

/** Tests that junctions, the older kind of directory links, can be read. */
main:
  if system.platform != system.PLATFORM-WINDOWS: return

  dir := directory.mkdtemp "/tmp/junction-test-"
  try:
    target := directory.realpath "$dir"
    target += "\\target"
    directory.mkdir target
    file.write-contents "content" --path="$target\\file.txt"

    junction := "$dir\\junction"
    // Unlike symbolic links, junctions don't need any special rights.
    pipe.backticks ["cmd", "/c", "mklink", "/J", junction, target]
    expect-equals target (file.readlink junction)
    expect-equals "content" (file.read-contents "$junction\\file.txt").to-string

    // Deleting the junction doesn't touch the target.
    directory.rmdir junction
    expect (file.is-file "$target\\file.txt")
  finally:
    directory.rmdir --recursive dir
