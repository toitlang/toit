// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import host.file

import .gold-tester

/**
Tests the error messages for lock files that were damaged by hand or by a merge.
*/

main args:
  with-gold-tester args: test it

test tester/GoldTester:
  tester.gold "10-install" [
    ["pkg", "init"],
    ["pkg", "registry", "add", "test-reg", "--local", "registry"],
    ["pkg", "install", "foo"],
    ["package.lock"],
  ]
  lock-path := "$tester.working-dir/package.lock"
  lock := (file.read-contents lock-path).to-string

  test-lock := : | name/string content/string |
    file.write-contents --path=lock-path content
    tester.gold name [
      ["pkg", "install"],
      ["pkg", "uninstall", "foo"],
    ]

  test-lock.call "20-conflict" """
      <<<<<<< ours
      $lock=======
      $lock>>>>>>> theirs
      """
  test-lock.call "30-missing-hash" (lock.replace "    hash:" "    hsh:")
  test-lock.call "40-missing-package" (lock.replace "  foo: " "  foo: not-")
