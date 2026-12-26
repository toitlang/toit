// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import .lsp-client show LspClient run-client-test
import ...tools.lsp.server.utils show
    TextChangeBuffer apply-text-change offset-for-position utf-16-size
import ...tools.lsp.server.documents show OpenedDocument
import expect show *
import system
import system show platform

main args:
  test-offsets
  test-edge-cases
  test-buffer
  test-many-changes
  // We are reaching into the server, so we must not spawn the server as
  // a process.
  run-client-test args --no-spawn-process: test it
  // Since we used '--no-spawn-process' we must exit 0.
  exit 0

DRIVE ::= platform == system.PLATFORM-WINDOWS ? "c:" : ""
FILE-PATH ::= "$DRIVE/tmp/incremental-sync.toit"

test-offsets:
  // "𝄞" is outside the basic multilingual plane: 4 bytes in UTF-8, and
  // 2 code units in UTF-16. "é" has 2 bytes, and "€" 3 bytes. Both are a
  // single UTF-16 code unit.
  content := "ab\né€𝄞x\r\nlast"
  expect-equals 0 (offset-for-position content --line=0 --character=0)
  expect-equals 2 (offset-for-position content --line=0 --character=2)
  // Positions after the end of the line are moved to the end of the line.
  expect-equals 2 (offset-for-position content --line=0 --character=10)
  expect-equals 3 (offset-for-position content --line=1 --character=0)
  expect-equals 5 (offset-for-position content --line=1 --character=1)
  expect-equals 8 (offset-for-position content --line=1 --character=2)
  expect-equals 12 (offset-for-position content --line=1 --character=4)
  expect-equals 13 (offset-for-position content --line=1 --character=5)
  // The '\r' is part of the line terminator.
  expect-equals 13 (offset-for-position content --line=1 --character=6)
  expect-equals 15 (offset-for-position content --line=2 --character=0)
  expect-equals 19 (offset-for-position content --line=2 --character=4)
  expect-equals 19 (offset-for-position content --line=2 --character=5)
  // Lines after the end are moved to the end of the content.
  expect-equals 19 (offset-for-position content --line=3 --character=0)

  expect-equals 0 (utf-16-size content 3 3)
  expect-equals 1 (utf-16-size content 3 5)
  expect-equals 2 (utf-16-size content 3 8)
  expect-equals 4 (utf-16-size content 3 12)
  expect-equals 5 (utf-16-size content 3 13)

  expect-equals "aXb\né€𝄞x\r\nlast"
      apply-text-change content --start-line=0 --start-character=1 --end-line=0 --end-character=1 --new-text="X"
  expect-equals "ab\né€𝄞x\r\n"
      apply-text-change content --start-line=2 --start-character=0 --end-line=2 --end-character=4 --new-text=""
  expect-equals "ab\néYx\r\nlast"
      apply-text-change content --start-line=1 --start-character=1 --end-line=1 --end-character=4 --new-text="Y"
  expect-equals "a-last"
      apply-text-change content --start-line=0 --start-character=1 --end-line=2 --end-character=0 --new-text="-"

change content/string start-line/int start-character/int end-line/int end-character/int new-text/string -> string:
  return apply-text-change content
      --start-line=start-line
      --start-character=start-character
      --end-line=end-line
      --end-character=end-character
      --new-text=new-text

test-edge-cases:
  // An empty document.
  expect-equals "X" (change "" 0 0 0 0 "X")
  expect-equals "X" (change "" 5 3 7 1 "X")
  expect-equals "" (change "" 0 0 3 0 "")

  // Positions after the end of the document.
  expect-equals "ab\ncdX" (change "ab\ncd" 5 0 9 9 "X")
  expect-equals "ab\ncX" (change "ab\ncd" 1 1 9 0 "X")
  expect-equals "ab\ncdX" (change "ab\ncd" 1 9 1 9 "X")
  expect-equals "ab\nX" (change "ab\n" 1 0 1 0 "X")
  expect-equals "ab\nX" (change "ab\n" 2 0 2 0 "X")

  // An end after the end of a line doesn't remove the line terminator.
  expect-equals "aX\r\ncd" (change "ab\r\ncd" 0 1 0 99 "X")
  expect-equals "aX\ncd" (change "ab\ncd" 0 1 0 99 "X")
  expect-equals "abX\r\ncd" (change "ab\r\ncd" 0 99 0 99 "X")
  // A '\r' that isn't followed by a '\n' is a normal character.
  expect-equals "aX" (change "a\rb" 0 1 0 3 "X")

  // Negative values are treated as 0.
  expect-equals "Xb" (change "ab" -1 -5 0 1 "X")
  expect-equals "ab\nXd" (change "ab\ncd" 1 -1 1 1 "X")
  expect-equals "Xab" (change "ab" -3 -1 -2 -7 "X")
  // A negative line is the first line, so this range is inverted.
  expect-equals "Xb\ncd" (change "ab\ncd" -1 1 0 0 "X")

  // The '𝄞' needs two UTF-16 code units: it is at the characters 1 and 2.
  content := "a𝄞b"
  expect-equals 1 (offset-for-position content --line=0 --character=1)
  expect-equals 1 (offset-for-position content --line=0 --character=1 --round-up)
  // A position in the middle of the character is moved to its start or end.
  expect-equals 1 (offset-for-position content --line=0 --character=2)
  expect-equals 5 (offset-for-position content --line=0 --character=2 --round-up)
  expect-equals 5 (offset-for-position content --line=0 --character=3)
  // A range that starts or ends in the middle of the character replaces the
  // whole character.
  expect-equals "aXb" (change content 0 2 0 3 "X")
  expect-equals "aXb" (change content 0 1 0 2 "X")
  expect-equals "aX" (change content 0 2 0 4 "X")
  expect-equals "Xb" (change content 0 0 0 2 "X")
  // Also when the range is inverted.
  expect-equals "aXb" (change content 0 3 0 2 "X")
  // An empty range stays empty. The text is inserted in front of the character.
  expect-equals "aX𝄞b" (change content 0 2 0 2 "X")

/**
A simple implementation of $offset-for-position for ASCII texts.
*/
reference-offset content/string line/int character/int -> int:
  offset := 0
  current-line := 0
  while current-line < line:
    while offset < content.size and content[offset] != '\n': offset++
    if offset == content.size: return offset
    offset++
    current-line++
  column := 0
  while offset < content.size and column < character:
    if content[offset] == '\n': break
    if content[offset] == '\r' and offset + 1 < content.size and content[offset + 1] == '\n': break
    offset++
    column++
  return offset

/**
Applies many changes to the same buffer.

The buffer caches the starts of the lines. The cache must stay correct when
  changes add and remove lines, in any order.
*/
test-buffer:
  // A simple random number generator, so that the test is reproducible.
  seed := 12345
  next := : | limit/int |
    seed = (seed * 1103515245 + 12345) & 0x7fff_ffff
    (seed >> 8) % limit

  texts := ["", "x", "\n", "ab\ncd", "\r\n", "one\ntwo\r\nthree\n", "\n\n\n", "tail"]
  expected := "first\nsecond\r\nthird\n\nfifth"
  buffer := TextChangeBuffer expected
  500.repeat:
    start-line := (next.call 12) - 1
    start-character := (next.call 9) - 1
    // Most ranges are small and not inverted, as in real edits.
    end-line := start-line + (next.call 4) - 1
    end-character := (next.call 9) - 1
    text := texts[next.call texts.size]

    start := reference-offset expected start-line start-character
    end := reference-offset expected end-line end-character
    expected = expected[..min start end] + text + expected[max start end..]
    // Keep the document small, so that positions frequently hit all lines.
    if expected.size > 200:
      text = ""
      expected = ""
      start-line = 0
      start-character = 0
      end-line = 1_000_000
      end-character = 0

    buffer.replace
        --start-line=start-line
        --start-character=start-character
        --end-line=end-line
        --end-character=end-character
        --new-text=text
    expect-equals expected buffer.to-string
    line := next.call 12
    character := next.call 9
    expect-equals
        reference-offset expected line character
        buffer.offset-for-position --line=line --character=character

LARGE-LINE-COUNT ::= 5000
LARGE-CHANGE-COUNT ::= 3000

large-document -> string:
  lines := List LARGE-LINE-COUNT: "// This is line number $it of the document.\n"
  return lines.join ""

/**
The content of the $large-document after an 'x' was inserted in front of
  each of its last $LARGE-CHANGE-COUNT lines.
*/
large-document-changed -> string:
  lines := List LARGE-LINE-COUNT:
    prefix := it >= LARGE-LINE-COUNT - LARGE-CHANGE-COUNT ? "x" : ""
    "$prefix// This is line number $it of the document.\n"
  return lines.join ""

/**
Changes to a large document must be fast.

Finding the position of a change used to take 100+ms on a document of this
  size, which made the server unresponsive when an editor sent many changes
  at once.
*/
test-many-changes:
  content := large-document
  expected := large-document-changed
  start := Time.monotonic-us
  // Multi-cursor edits are sent from the bottom to the top.
  buffer := TextChangeBuffer content
  LARGE-CHANGE-COUNT.repeat:
    line := LARGE-LINE-COUNT - 1 - it
    buffer.replace --start-line=line --start-character=0 --end-line=line --end-character=0 --new-text="x"
  expect-equals expected buffer.to-string
  // From the top to the bottom.
  buffer = TextChangeBuffer content
  LARGE-CHANGE-COUNT.repeat:
    line := LARGE-LINE-COUNT - LARGE-CHANGE-COUNT + it
    buffer.replace --start-line=line --start-character=0 --end-line=line --end-character=0 --new-text="x"
  expect-equals expected buffer.to-string
  // Single changes, as when typing at the end of the document.
  100.repeat:
    content = apply-text-change content
        --start-line=LARGE-LINE-COUNT
        --start-character=0
        --end-line=LARGE-LINE-COUNT
        --end-character=0
        --new-text="x"
  expect (content.ends-with ".\n$("x" * 100)")
  duration := Duration --us=(Time.monotonic-us - start)
  print "Applied the changes to the buffers in $duration"
  // This takes less than a second on a loaded machine. It took several
  // minutes when each change searched its line from the start of the document.
  expect duration < (Duration --s=60)

opened-document client/LspClient --path/string=FILE-PATH -> OpenedDocument?:
  return client.server.documents_.get-opened --uri=(client.to-uri path)

content-of client/LspClient -> string:
  return (opened-document client).content

ranged-change start-line start-character end-line end-character text/string -> Map:
  return {
    "range": {
      "start": { "line": start-line, "character": start-character },
      "end": { "line": end-line, "character": end-character },
    },
    "text": text,
  }

test client/LspClient:
  capabilities := client.initialize-result["capabilities"]
  // The server asks for incremental changes.
  expect-equals 2 capabilities["textDocumentSync"]["change"]
  // The server needs the text at saves to resynchronize.
  expect-equals true capabilities["textDocumentSync"]["save"]["includeText"]

  client.send-did-open --path=FILE-PATH --text="main:\n  print 1\n"
  expect-equals 0 (client.diagnostics-for --path=FILE-PATH).size

  // Replace the '1' with an unresolved identifier.
  client.send-did-change-incremental --path=FILE-PATH [[1, 8, 1, 9, "unresolved"]]
  expect-equals "main:\n  print unresolved\n" (content-of client)
  diagnostics := client.diagnostics-for --path=FILE-PATH
  expect-equals 1 diagnostics.size
  expect-equals 1 diagnostics[0]["range"]["start"]["line"]
  expect-equals 8 diagnostics[0]["range"]["start"]["character"]

  // Insert a declaration in front. Multiple changes in one notification are
  // applied in order: the second change refers to the result of the first.
  client.send-did-change-incremental --path=FILE-PATH [
    [1, 0, 1, 0, "  resolved := \"𝄞\"\n"],
    [2, 8, 2, 10, ""],
  ]
  expect-equals "main:\n  resolved := \"𝄞\"\n  print resolved\n" (content-of client)
  expect-equals 0 (client.diagnostics-for --path=FILE-PATH).size

  // Positions count UTF-16 code units. The '𝄞' counts as two.
  client.send-did-change-incremental --path=FILE-PATH [[1, 17, 1, 17, "!"]]
  expect-equals "main:\n  resolved := \"𝄞!\"\n  print resolved\n" (content-of client)

  // Delete over multiple lines.
  client.send-did-change-incremental --path=FILE-PATH [[1, 0, 2, 0, ""]]
  expect-equals "main:\n  print resolved\n" (content-of client)
  expect-equals 1 (client.diagnostics-for --path=FILE-PATH).size

  // Saving keeps the document open, so that later changes still apply.
  client.send-did-save --path=FILE-PATH
  expect-equals "main:\n  print resolved\n" (content-of client)
  // Editors include the saved text. If the server missed a change it
  // resynchronizes.
  client.send-did-save --path=FILE-PATH --text="main:\n  print 1\n"
  expect-equals "main:\n  print 1\n" (content-of client)
  expect-equals 0 (client.diagnostics-for --path=FILE-PATH).size
  client.send-did-save --path=FILE-PATH --text="main:\n  print resolved\n"
  expect-equals 1 (client.diagnostics-for --path=FILE-PATH).size

  // All changes of a notification are applied, in order.
  client.send-did-change-incremental --path=FILE-PATH [[1, 8, 1, 16, "foo"], [1, 8, 1, 11, "resolved"]]
  expect-equals "main:\n  print resolved\n" (content-of client)
  // Inverted ranges are tolerated.
  client.send-did-change-incremental --path=FILE-PATH [[1, 16, 1, 8, "resolved"]]
  expect-equals "main:\n  print resolved\n" (content-of client)
  client.send-did-change-incremental --path=FILE-PATH [[1, 8, 1, 16, "2"]]
  expect-equals "main:\n  print 2\n" (content-of client)
  expect-equals 0 (client.diagnostics-for --path=FILE-PATH).size

  // A change without range still replaces the whole document.
  client.send-did-change --path=FILE-PATH "main:\n  print 3\n"
  expect-equals "main:\n  print 3\n" (content-of client)

  // The positions of the outline count UTF-16 code units too.
  client.send-did-change --path=FILE-PATH "/* 𝄞 */ foo:\nmain:\n"
  outline := client.send-outline-request --path=FILE-PATH
  foo := outline.filter: it["name"] == "foo"
  expect-equals 1 foo.size
  // In bytes the name would start at 11.
  expect-equals 9 foo[0]["selectionRange"]["start"]["character"]
  expect-equals 12 foo[0]["selectionRange"]["end"]["character"]

  test-save-revision client
  test-mixed-changes client
  test-unopened client
  test-reopen client
  test-malformed client
  test-many-changes client

/**
A save that resynchronizes the document must give it a new revision.
Otherwise, the results of an analysis that ran on the old content would be
  taken as up to date.
*/
test-save-revision client/LspClient:
  client.send-did-change --path=FILE-PATH "main:\n  print 4\n"
  document := opened-document client
  revision := document.revision
  // A save with the same text or without text doesn't change anything.
  client.send-did-save --path=FILE-PATH --text="main:\n  print 4\n"
  client.send-did-save --path=FILE-PATH
  expect-equals revision document.revision
  client.send-did-save --path=FILE-PATH --text="main:\n  print 5\n"
  expect-equals "main:\n  print 5\n" document.content
  expect document.revision > revision

test-mixed-changes client/LspClient:
  // A full change followed by a ranged change, which applies to the new text.
  client.send-did-change-raw --path=FILE-PATH [
    { "text": "main:\n  print 6\n" },
    ranged-change 1 8 1 9 "unresolved",
  ]
  expect-equals "main:\n  print unresolved\n" (content-of client)
  expect-equals 1 (client.diagnostics-for --path=FILE-PATH).size

  // A ranged change followed by a full change, which replaces everything.
  client.send-did-change-raw --path=FILE-PATH [
    ranged-change 0 0 0 0 "garbage",
    { "text": "main:\n  print 7\n" },
    ranged-change 1 8 1 9 "8",
  ]
  expect-equals "main:\n  print 8\n" (content-of client)
  expect-equals 0 (client.diagnostics-for --path=FILE-PATH).size

  // A notification without changes.
  client.send-did-change-raw --path=FILE-PATH []
  expect-equals "main:\n  print 8\n" (content-of client)

test-unopened client/LspClient:
  unopened := "$DRIVE/tmp/incremental-sync-unopened.toit"
  // There is no text a ranged change could be applied to.
  client.send-did-change-incremental --path=unopened [[0, 0, 0, 0, "main:\n"]]
  expect-null (opened-document client --path=unopened)
  client.send-did-change-raw --path=unopened []
  expect-null (opened-document client --path=unopened)
  // A save doesn't open a document.
  client.send-did-save --path=unopened --text="main:\n"
  expect-null (opened-document client --path=unopened)
  client.send-did-save --path=unopened
  expect-null (opened-document client --path=unopened)
  // The server is still working.
  client.send-did-change-incremental --path=FILE-PATH [[1, 8, 1, 9, "9"]]
  expect-equals "main:\n  print 9\n" (content-of client)

test-reopen client/LspClient:
  client.send-did-close --path=FILE-PATH
  expect-null (opened-document client)
  // Changes after the close are ignored.
  client.send-did-change-incremental --path=FILE-PATH [[0, 0, 0, 0, "x"]]
  expect-null (opened-document client)
  // Changes after a reopen apply to the new text.
  client.send-did-open --path=FILE-PATH --text="main:\n  print unresolved\n"
  expect-equals 1 (client.diagnostics-for --path=FILE-PATH).size
  client.send-did-change-incremental --path=FILE-PATH [[1, 8, 1, 18, "10"]]
  expect-equals "main:\n  print 10\n" (content-of client)
  expect-equals 0 (client.diagnostics-for --path=FILE-PATH).size

test-malformed client/LspClient:
  messages := []
  client.install-handler "window/logMessage":: | params/Map |
    messages.add params["message"]
    null

  // Integers are sometimes sent as floats.
  client.send-did-change-raw --path=FILE-PATH [ranged-change 1.0 8.0 1.0 10.0 "11"]
  expect-equals "main:\n  print 11\n" (content-of client)
  expect messages.is-empty

  // A malformed change is reported. None of the changes of the notification
  // are applied.
  [
    ranged-change 1 "8" 1 10 "bad",
    ranged-change 1 8.5 1 10 "bad",
    ranged-change null 8 1 10 "bad",
    { "range": { "start": { "line": 1, "character": 8 } }, "text": "bad" },
    { "range": "bad", "text": "bad" },
    { "range": { "start": { "line": 1, "character": 8 }, "end": { "line": 1, "character": 10 } } },
    { "text": 42 },
  ].do: | malformed |
    messages.clear
    client.send-did-change-raw --path=FILE-PATH [
      ranged-change 0 0 0 0 "// Valid.\n",
      malformed,
    ]
    expect-equals "main:\n  print 11\n" (content-of client)
    expect-equals 1 messages.size
    expect (messages[0].contains "Couldn't apply change")

  client.install-handler "window/logMessage" null
  // The server is still working. The editor's text is now different from the
  // server's text, but a full change resynchronizes.
  client.send-did-change --path=FILE-PATH "main:\n  print unresolved\n"
  expect-equals "main:\n  print unresolved\n" (content-of client)
  expect-equals 1 (client.diagnostics-for --path=FILE-PATH).size
  client.send-did-change-incremental --path=FILE-PATH [[1, 8, 1, 18, "12"]]
  expect-equals "main:\n  print 12\n" (content-of client)
  expect-equals 0 (client.diagnostics-for --path=FILE-PATH).size

/**
Sends many changes in one notification, as editors do for multi-cursor
  edits or when replacing all occurrences of a string.
*/
test-many-changes client/LspClient:
  client.send-did-change --path=FILE-PATH large-document
  changes := List LARGE-CHANGE-COUNT:
    line := LARGE-LINE-COUNT - 1 - it
    [line, 0, line, 0, "x"]
  start := Time.monotonic-us
  client.send-did-change-incremental --path=FILE-PATH changes
  duration := Duration --us=(Time.monotonic-us - start)
  expect-equals large-document-changed (content-of client)
  print "The server applied the changes in $duration"
  // This takes about a second on a loaded machine. It took more than ten
  // minutes when each change searched its line from the start of the document.
  expect duration < (Duration --s=120)
