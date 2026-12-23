// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import host.directory
import host.file

import .gold-tester

/**
Tests that the lock file has valid package IDs for local packages, even if
  their directory has a name that isn't a valid ID.
*/

main args:
  with-gold-tester args: test it

test tester/GoldTester:
  dir := tester.working-dir
  create := : | path/string name/string dependencies/string |
    directory.mkdir --recursive "$dir/$path/src"
    file.write-contents --path="$dir/$path/package.yaml" "name: $name\n$dependencies"
    file.write-contents --path="$dir/$path/src/$(name).toit" "name -> string: return \"$name\"\n"

  create.call "my lib" "spaces" ""
  create.call "my_lib" "underscore" ""
  create.call "sub/my_lib" "other-underscore" ""
  create.call "büro+x" "non-ascii" "dependencies:\n  spaces:\n    path: ../my lib\n"

  file.write-contents --path="$dir/main.toit" """
      import non-ascii
      import other-underscore
      import spaces
      import underscore

      main:
        print spaces.name
        print underscore.name
        print other-underscore.name
        print non-ascii.name
      """

  tester.gold "test" [
    ["pkg", "init"],
    ["pkg", "install", "--local", "my lib"],
    ["pkg", "install", "--local", "my_lib"],
    ["pkg", "install", "--local", "sub/my_lib"],
    ["pkg", "install", "--local", "büro+x"],
    ["package.lock"],
    ["exec", "main.toit"],
  ]
