// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import host.file

import .gold-tester

main args:
  with-gold-tester args: test it

/**
Tests that 'package.yaml' files may contain entries without a value.
*/
test tester/GoldTester:
  tester.gold "test" [
    ["pkg", "install"],
    ["pkg", "install", "--local", "dep"],
    ["package.lock"],
    ["pkg", "install"],
  ]

  // The user started to write a dependency.
  file.write-contents --path="$tester.working-dir/package.yaml" """
      dependencies:
        foo:
          path:
      """
  tester.gold "missing-path" [["pkg", "install"]]
