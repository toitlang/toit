// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import .lsp-client show LspClient run-client-test
import ...tools.lsp.server.rpc show RpcConnection
import expect show *
import host.directory
import host.file
import io

/**
Tests that the server doesn't return or keep results of older versions of
  the documents.
*/
main args:
  test-content-type
  run-client-test args: test it

LIB ::= "foo x:\n"
LIB-ERROR ::= "foo x y:\n  return unresolved\n"
USER ::= "import .lib\nmain: foo 1\n"

test client/LspClient:
  dir := directory.mkdtemp "/tmp/test-stale-results-"
  try:
    test-outline client "$dir/outline.toit"
    test-close client "$dir/close"
    test-close-unsaved client "$dir/unsaved"
    test-deleted client "$dir/deleted"
    test-recreated client "$dir/recreated"
    test-created client "$dir/created"
  finally:
    directory.rmdir --recursive dir

write path/string content/string -> string:
  file.write-contents --path=path content
  return path

/** Writes a library and a file that uses it, and opens both. */
create client/LspClient dir/string -> List:
  directory.mkdir dir
  lib := write "$dir/lib.toit" LIB
  user := write "$dir/user.toit" USER
  client.send-did-open --path=lib
  client.send-did-open --path=user
  check client lib 0
  check client user 0
  return [lib, user]

check client/LspClient path/string expected-errors/int:
  expect-equals expected-errors (client.diagnostics-for --path=path).size

test-outline client/LspClient path/string:
  check-position := : | line/int character/int |
    symbols := client.send-outline-request --path=path
    expect-equals 1 symbols.size
    start := symbols[0]["selectionRange"]["start"]
    expect-equals line start["line"]
    expect-equals character start["character"]

  write path "foo:\n"
  client.send-did-open --path=path
  check-position.call 0 0

  // Editors ask for the outline while the analysis is still running.
  client.always-wait-for-idle = false
  client.send-did-change --path=path "\n\nfoo:\n"
  check-position.call 2 0
  // The columns are in UTF-16 code units.
  content := "\n\n\n/* äö𝄞 */ foo:\n"
  client.send-did-change --path=path content
  check-position.call 3 11
  // The same when the document has been saved in the meantime.
  content = "\n$content"
  client.send-did-change --path=path content
  write path content
  client.send-did-save --path=path
  check-position.call 4 11
  client.always-wait-for-idle = true
  client.wait-for-idle

test-close client/LspClient dir/string:
  files := create client dir
  lib := files[0]
  user := files[1]
  client.send-did-change --path=lib LIB-ERROR
  check client lib 1
  check client user 1
  // Closing without saving discards the changes.
  client.send-did-close --path=lib
  check client lib 0
  check client user 0

test-close-unsaved client/LspClient dir/string:
  directory.mkdir dir
  lib := "$dir/lib.toit"
  user := write "$dir/user.toit" USER
  client.send-did-open --path=lib --text="foo x: return unresolved\n"
  client.send-did-open --path=user
  check client lib 1
  check client user 0
  // The document doesn't exist anymore.
  client.send-did-close --path=lib
  check client lib 0
  expect-not (client.diagnostics-for --path=user).is-empty

test-deleted client/LspClient dir/string:
  files := create client dir
  lib := files[0]
  user := files[1]
  user2 := write "$dir/user2.toit" USER
  client.send-did-open --path=user2
  client.send-did-save --path=user2
  client.send-did-close --path=user2
  file.delete user2
  // The deleted file must not prevent the analysis of the other one.
  client.send-did-change --path=lib LIB-ERROR
  check client user 1
  client.send-did-change --path=lib LIB
  check client user 0

test-recreated client/LspClient dir/string:
  files := create client dir
  lib := files[0]
  user := files[1]
  client.send-did-save --path=lib
  client.send-did-close --path=lib
  file.delete lib
  client.send-analyze-many --paths=[lib]
  write lib LIB
  client.send-did-open --path=lib
  // The server must still know that 'user' depends on 'lib'.
  client.send-did-change --path=lib LIB-ERROR
  check client user 1

test-created client/LspClient dir/string:
  directory.mkdir dir
  // The import can't be resolved yet.
  user := write "$dir/user.toit" USER
  client.send-did-open --path=user
  expect-not (client.diagnostics-for --path=user).is-empty
  // A new file is usually opened while it is still empty.
  lib := write "$dir/lib.toit" ""
  client.send-did-open --path=lib
  check client user 1  // Unresolved 'foo'.
  client.send-did-change --path=lib LIB
  check client user 0

test-content-type:
  packet := """{"id": 1}"""
  [
    "",
    "Content-Type: application/vscode-jsonrpc; charset=utf-8\r\n",
    "Content-Type: application/vscode-jsonrpc; charset=utf8\r\n",
  ].do: | content-type/string |
    message := "Content-Length: $packet.size\r\n$content-type\r\n$packet"
    connection := RpcConnection (io.Reader message.to-byte-array) io.Buffer
    expect-equals 1 connection.read["id"]
