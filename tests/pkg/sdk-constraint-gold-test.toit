// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import host.directory
import host.file

import .gold-tester

/**
Tests SDK constraints that are not of the form '^x.y.z'.
*/

main args:
  with-gold-tester args: test it

test tester/GoldTester:
  dir := tester.working-dir
  directory.mkdir --recursive "$dir/local/src"
  file.write-contents --path="$dir/local/package.yaml" """
      name: local
      environment:
        sdk: ">=2.0.0-alpha.10"
      """

  test-constraint := : | name/string constraint/string |
    file.write-contents --path="$dir/package.yaml" """
        environment:
          sdk: "$constraint"
        dependencies:
          local:
            path: local
        """
    tester.gold name [
      ["package.yaml"],
      ["pkg", "install", "--recompute"],
      ["package.lock"],
    ]

  test-constraint.call "10-lower-bound" ">=1.20.0"
  test-constraint.call "20-range" "<3.0.0,>=2.0.0-alpha.20,!=2.1.0"
  test-constraint.call "30-exact" "2.0.0-alpha.30"
  // There is no version we could write into the lock file.
  test-constraint.call "40-no-lower-bound" "<3.0.0"
