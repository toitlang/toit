// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import .lsp-client show LspClient run-client-test
import expect show *

/**
Tests that the server refuses to rename to something that isn't an identifier.
*/

main args:
  run-client-test args: test it

test client/LspClient:
  path := "/tmp/rename-name.toit"
  client.send-did-open --path=path --text="""
    some-function:
      return 499

    main:
      some-function
    """

  ["other", "other-name", "other_name", "x1", "a-1", "_private", "class-name"].do: | name/string |
    result := client.send-rename-request --path=path 0 0 name
    edits := result["changes"][client.to-uri path]
    expect-equals 2 edits.size
    edits.do: expect-equals name it["newText"]

  ["", "1x", "-a", "a-", "a--b", "with space", "a.b", "a:", "class", "_", "null", "ä"].do: | name/string |
    // The client returns the error object for requests that fail.
    response := client.send-rename-request --path=path 0 0 name
    expect-not (response.contains "changes")
    expect (response["message"].starts-with "Not a valid name")
