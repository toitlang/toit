// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import .lsp-client show LspClient run-client-test

import expect show *
import host.directory

// The outline must only show what is in the source.
EXPECTED ::= [
  "Door 5:13",
  "  counter 6:2",
  "  helper 8:2",
  "  open 7:2 by",
  "Door.closed 10:16",
  "  enter 11:4",
  "  open 12:4 by",
  "Door.opened 14:8",
  "  leave 16:4",
  "  since 14:15",
  "  tries 15:4",
  "Door.slim 22:10",
  "  open 23:6 by",
  "Door.wide 18:18",
  "  local 20:6",
  "  run 19:6",
]

main args:
  run-client-test args: test it "$(directory.cwd)/statemachine-outline.toit"

test client/LspClient path/string:
  client.send-did-open --path=path
  expect-equals 0 (client.diagnostics-for --path=path).size

  actual := []
  add := null
  add = :: |symbols indentation|
    symbols = symbols.sort: | a b | a["name"].compare-to b["name"]
    symbols.do: |symbol|
      start := symbol["selectionRange"]["start"]
      detail := symbol.get "detail" --if-absent=: ""
      line := "$indentation$symbol["name"] $start["line"]:$start["character"]"
      if detail and detail != "": line += " $detail"
      actual.add line
      add.call (symbol.get "children" --if-absent=: []) "$indentation  "
  add.call (client.send-outline-request --path=path) ""
  if actual != EXPECTED: print (actual.join "\n")
  expect-structural-equals EXPECTED actual

  // There is one token for the machine, and one for each state. They must not overlap.
  tokens := (client.send-semantic-tokens-request --path=path)["data"]
  expect-equals (5 * 5) tokens.size
