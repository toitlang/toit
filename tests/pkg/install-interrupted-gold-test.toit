// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import host.directory
import host.file
import system

import .gold-tester

/**
Tests that an install works after an earlier one was interrupted.
*/

main args:
  with-gold-tester --with-git-pkg-registry args: test it

test tester/GoldTester:
  packages-dir := "$tester.working-dir/.packages"
  contents-path := "$packages-dir/contents.json"
  lock-path := "$packages-dir/.lock"

  tester.run [["pkg", "init"], ["pkg", "install", "pkg1"]]
  pkg-dir := tester.package-cache-path "pkg/pkg1" --version="1.0.0"
  source-path := "$pkg-dir/src/pkg1.toit"
  source := file.read-contents source-path
  contents := file.read-contents contents-path

  // The process was killed while it held the lock.
  directory.mkdir lock-path
  file.update-time lock-path --modification=(Time.now - (Duration --h=1))
  file.delete contents-path
  tester.gold "stale-lock" [["pkg", "install"]]
  expect-not (file.is-directory lock-path)
  expect-equals contents (file.read-contents contents-path)

  // The process was killed while it extracted the package.
  file.delete contents-path
  file.delete "$pkg-dir/.toit-git"
  writable := system.platform == system.PLATFORM-WINDOWS
      ? file.WINDOWS-FILE-ATTRIBUTE-NORMAL
      : 0b110_100_100
  file.chmod source-path writable
  file.write-contents source[..source.size / 2] --path=source-path
  tester.gold "partial-package" [["pkg", "install"]]
  expect-equals source (file.read-contents source-path)
  expect (file.is-file "$pkg-dir/.toit-git")

  // The process was killed while it wrote the 'contents.json' file.
  [#[], contents[..contents.size / 2]].do: | partial/ByteArray |
    file.write-contents partial --path=contents-path
    tester.gold "partial-contents" [["pkg", "install"]]
    expect-equals contents (file.read-contents contents-path)
