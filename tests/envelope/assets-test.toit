// Copyright (C) 2024 Toitware ApS.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import .util show EnvelopeTest with-test

main args:
  test-assets args --no-combine
  test-assets args --combine

test-assets args/List --combine/bool:
  with-test args: | test/EnvelopeTest |
    test.install --name="hello" --source-path="./assets-source.toit" --keep-source=combine --assets={
      "message": "hello",
      "message2": "world",
    }
    test.extract-to-dir --dir-path=test.tmp-dir --flags=(combine ? ["--combine"] : [])
    ota0 := "$test.tmp-dir/ota0"
    output := test.backticks ota0
    expect (output.contains "hello")
    expect (output.contains "world")
