// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import .gold-tester

/**
Tests the installation of packages where the highest version is a pre-release.
*/

main args:
  with-gold-tester args: test it

test tester/GoldTester:
  tester.gold "10-install" [
    ["pkg", "init"],
    ["pkg", "registry", "add", "test-reg", "--local", "registry-pre"],
    ["// Uses the highest version that is released."],
    ["pkg", "install", "stable"],
    ["// There are only pre-releases."],
    ["pkg", "install", "early"],
    ["// An explicit pre-release."],
    ["pkg", "install", "stable@3.0.0-rc.1", "--prefix=candidate"],
    ["package.yaml"],
    ["package.lock"],
  ]
