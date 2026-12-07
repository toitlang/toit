// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

// A program can be started with any number of long command-line arguments.
// A message has room for only a few out-of-line strings; the others are
// sent inline. Used to fail with "Failed to start container" for more than
// eight arguments of more than 128 bytes (spawn-many-arguments-input.toit).

import expect show *
import host.pipe

main args:
  toit-run := args[0]
  input := "tests/spawn-many-arguments-input.toit"
  [129, 1000].do: | size/int |
    [1, 8, 9, 10, 20].do: | count/int |
      program-args := List count: "x" * size
      process := pipe.fork
          --use-path
          --create-stdout
          --create-stderr
          toit-run
          [toit-run, input] + program-args
      stdout := process.stdout.in.read-all.to-string
      stderr := process.stderr.in.read-all.to-string
      exit-value := process.wait
      exit-code := pipe.exit-code exit-value
      expect (exit-code == 0) --message="size $size, count $count: $stderr"
      stdout = stdout.replace --all "\r\n" "\n"
      expect-equals "SIZES $(List count: size)\n" stdout
