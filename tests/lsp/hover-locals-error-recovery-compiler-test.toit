// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import .lsp-client show LspClient run-client-test
import expect show *
import system
import system show platform

/**
Tests that hover requests are answered when the source is broken.

The parser creates locals and parameters without name when it recovers
  from errors. The hover of such a declaration must not crash the compiler
  or the server.
*/

// A sequence of declarations without names.
BROKEN ::= """
  foo [] x/ --/int [--] .y:
    := 3
    /int := 4
    c := :: | /int [] |
    for ::= 0; ; :
    valid := 499
    print valid
  """

TIMEOUT-MS ::= 30_000

main args:
  run-client-test args: test it

test client/LspClient:
  // The path doesn't need to exist, as we provide the content for it.
  DRIVE ::= platform == system.PLATFORM-WINDOWS ? "c:" : ""
  path := "$DRIVE/non_existing_dir_toit_test/hover-locals.toit"

  client.send-did-open --path=path --text=BROKEN

  lines := BROKEN.split "\n"
  answered := 0
  lines.size.repeat: | line-index/int |
    line/string := lines[line-index]
    // Include the position after the last character.
    (line.size + 1).repeat: | column/int |
      // A response of null is fine. The server just needs to answer.
      with-timeout --ms=TIMEOUT-MS:
        client.send-hover-request --path=path line-index column
      answered++
  expect answered > lines.size

  // The compiler still provides hovers for the valid parts of the file.
  valid-line := lines.index-of "  print valid"
  expect valid-line >= 0
  response := client.send-hover-request --path=path valid-line 9
  expect-not-null response
  contents := response["contents"]
  value/string := contents is Map ? contents["value"] : contents
  expect (value.contains "valid/int := ...")
