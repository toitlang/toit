// Copyright (C) 2020 Toitware ApS.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import ...tools.snapshot
import ...tools.lsp.server.client show with-lsp-client LspClient
import host.directory
import host.file
import host.pipe
import encoding.base64 as base64
import expect show *

run args/List --entry-path/string sources/Map={:} -> SnapshotBundle:
  toit/string := args[0]
  lsp-server/string := args[1]
  with-lsp-client
      --toit=toit
      --lsp-server=lsp-server
      --compiler-exe=toit
      --spawn-process  // Maybe a tiny bit slower, but easier to handle.
      --supports-config=false: |client/LspClient|
    sources.do: |path content|
      client.send-did-open --path=path --text=content
    snapshot-bundle := client.send-request "toit/snapshotBundle" { "uri": client.to-uri entry-path }
    if not snapshot-bundle or not snapshot-bundle["snapshot_bundle"]: throw "Unsuccessful compilation"
    result := SnapshotBundle (base64.decode snapshot-bundle["snapshot_bundle"])
    return result
  unreachable

/** Compiles the $source with the given $optimization-level. */
compile args/List --optimization-level/int source/string -> SnapshotBundle:
  toit/string := args[0]
  dir := directory.mkdtemp "/tmp/toit-optimizations-"
  try:
    source-path := "$dir/test.toit"
    snapshot-path := "$dir/test.snapshot"
    file.write-contents --path=source-path source
    exit-code := pipe.run-program [
      toit, "compile", "--snapshot", "-O$optimization-level", "-o", snapshot-path, source-path,
    ]
    expect-equals 0 exit-code
    return SnapshotBundle.from-file snapshot-path
  finally:
    directory.rmdir --recursive dir

extract-methods program/Program method-names/List -> Map:
  result := {:}
  method-names.do: result[it] = null
  methods := program.methods
  methods.do:
    debug-info := program.method-info-for it.id
    name := debug-info.prefix-string program
    if result.contains name:
      result.update name: |old|
        if not old:
          // No value yet.
          it
        else if old is List:
          // Already at least two entries.
          old.add it
          old
        else:
          // Switch from single value to list.
          [old, it]

  return result

target-of-invoke-static program/Program method/ToitMethod bci/int -> MethodInfo:
  assert: BYTE-CODES[method.bytecodes[bci]].name == "INVOKE_STATIC"
  dispatch-index := method.uint16 bci + 1
  target := program.dispatch-table[dispatch-index]
  return program.method-info-for target
