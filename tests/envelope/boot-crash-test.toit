// Copyright (C) 2024 Toitware ApS.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import .exit-codes
import .util show EnvelopeTest with-test

main args:
  test-crash args --no-combine
  test-crash args --combine

test-crash args/List --combine/bool:
  with-test args: | test/EnvelopeTest |
    test.install --name="crash" --source-path="./boot-crash-source.toit" --keep-source=combine
    test.extract-to-dir --dir-path=test.tmp-dir --flags=(combine ? ["--combine"] : [])
    output := test.boot-backticks test.tmp-dir --env={
      "BOOT_TEST_DIR": test.tmp-dir,
    }
    expect (output.contains "Test succeeded")
