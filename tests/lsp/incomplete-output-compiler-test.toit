// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import host.directory
import host.file
import system

import .lsp-client show LspClient run-client-test
import .mock-compiler

/**
Tests that the server survives compilers that die while they write their
  output, and files that can't be read.
*/

main args:
  run-client-test args --use-mock
      --pre-initialize=(: it.configuration["shouldWriteReproOnCrash"] = false):
    | client/LspClient mock-compiler/MockCompiler |
    test-incomplete-output client mock-compiler
  if system.platform != system.PLATFORM-WINDOWS:
    run-client-test args: | client/LspClient |
      test-unreadable-file client

test-incomplete-output client/LspClient mock-compiler/MockCompiler:
  // The path of an unsaved document is the same in the server and the compiler,
  // also on Windows.
  path := client.to-path "untitled:Untitled-1"
  client.send-did-open --path=path --text=""

  // The mock compiler exits normally after writing the incomplete output. If it
  // crashed, then its buffered output would be lost.
  incomplete-diagnostic := """
    WITH POSITION
    error
    $path
    1
    2
    1
    3
    some error
    """
  [
    // The end of the diagnostic is missing.
    incomplete-diagnostic,
    // The position is missing.
    "WITH POSITION\nerror\n$path\n1\n",
    // The summary is missing.
    "SUMMARY\n",
  ].do: | output/string |
    // Several times, since each blocked analysis takes one of the slots for
    // compilers.
    5.repeat:
      mock-compiler.set-analysis-result output
      client.send-did-change --path=path "foo"
      expect-null (client.diagnostics-for --path=path)

  // Requests are answered, even if they fail.
  mock-compiler.set-completion-result "foo\n1\n"
  response := client.send-completion-request --path=path 0 0
  expect (response is Map and response.contains "code")

  // The server still works.
  diagnostic := MockDiagnostic --path=path "some error" 1 2
  mock-compiler.set-mock-data --path=path (MockData [diagnostic] [])
  mock-compiler.set-analysis-result (mock-compiler.build-analysis-answer --path=path)
  client.send-did-change --path=path "foo"
  expect-equals 1 (client.diagnostics-for --path=path).size

test-unreadable-file client/LspClient:
  dir := directory.mkdtemp "/tmp/test-unreadable-"
  try:
    path := "$dir/main.toit"
    dep-path := "$dir/dep.toit"
    file.write-contents --path=path "import .dep\nmain:\n"
    file.write-contents --path=dep-path "foo:\n"
    file.chmod dep-path 0
    // Nothing to test if we are allowed to read all files.
    if not (catch: file.read-contents dep-path): return
    client.send-did-open --path=path
    diagnostics := client.diagnostics-for --path=path
    expect (diagnostics.any: it["message"].contains "dep")
  finally:
    directory.rmdir --force --recursive dir
