// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import .gold-tester

main args:
  with-gold-tester args: test it

test tester/GoldTester:
  // A local package given by an absolute path must get the same ID in
  // the prefixes and in the packages of the lock file.
  tester.gold "test" [
    ["pkg", "init"],
    ["pkg", "install", "--local", "$tester.working-dir/foo"],
    ["package.lock"],
    ["exec", "main.toit"],
  ]
