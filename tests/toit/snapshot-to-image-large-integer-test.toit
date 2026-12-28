// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import host.file

import .utils

/**
Converts a program with the same large integer as the initial value of
  global variables and as a literal into images for both word sizes.

1 << 30 is a Smi on the compiler's 64-bit machine, so the snapshot has the
  value several times, but needs a large integer on a 32-bit machine. The
  conversion used to fail with "Large integers should be deduplicated".
*/

main args:
  toit-exe := ToitExecutable args

  with-tmp-dir: | tmp-dir/string |
    src-path := "$tmp-dir/large.toit"
    file.write-contents --path=src-path """
      A := 1073741824
      B := 1073741824
      C := 4611686018427387904
      D := 4611686018427387904
      main:
        print "\$A \$B \$(1073741824) \$C \$D \$(4611686018427387904)"
        A = 1
        B = 2
        C = 3
        D = 4
      """

    snapshot := "$tmp-dir/large.snapshot"
    toit-exe.backticks ["compile", "-o", snapshot, "--snapshot", src-path]

    [32, 64].do: | bits |
      image := "$tmp-dir/large$(bits).image"
      toit-exe.backticks [
        "tool", "snapshot-to-image",
        "-o", image,
        "-m$bits",
        "--format=binary",
        snapshot,
      ]
      expect (file.read-contents image).size > 0

    // Several word sizes in one go, through the same code.
    toit-exe.backticks [
      "tool", "snapshot-to-image",
      "-o", "$tmp-dir/large.ubjson",
      "-m32", "-m64",
      "--format=ubjson",
      snapshot,
    ]
