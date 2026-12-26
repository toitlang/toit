// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import ar show ArReader
import encoding.base64
import encoding.ubjson
import expect show *
import host.file

import .utils

main args:
  toit-exe := ToitExecutable args

  with-tmp-dir: | tmp-dir/string |
    source := "$tmp-dir/hello.toit"
    file.write-contents --path=source "main: print 499"
    snapshot := "$tmp-dir/hello.snapshot"
    toit-exe.backticks ["compile", "--snapshot", "-o", snapshot, source]
    stripped := "$tmp-dir/stripped.snapshot"
    toit-exe.backticks ["compile", "--snapshot", "--strip", "-o", stripped, source]

    message := create-message snapshot
    decode := : | arguments/List | toit-exe.fork (["decode"] + arguments)

    expected := (decode.call ["--snapshot", snapshot, message]).stdout
    expect (expected.contains "TEST_ERROR")
    expect (expected.contains ".toit:")  // The stack trace.

    // Messages that are copied from a terminal often contain line breaks.
    [
      "$message\r",
      " $message\n",
      "$message[..20]\r\n$message[20..]",
    ].do:
      result/ForkResult := decode.call ["--snapshot", snapshot, it]
      expect-equals 0 result.exit-code
      expect-equals expected result.stdout

    // Without a usable snapshot there is no stack trace.
    result/ForkResult := decode.call [message]
    expect-equals 0 result.exit-code
    expect (result.stdout.contains "TEST_ERROR")
    expect (result.stderr.contains "No snapshot found")
    result = decode.call ["--snapshot", stripped, message]
    expect-equals 0 result.exit-code
    expect (result.stdout.contains "TEST_ERROR")
    expect (result.stderr.contains "--strip")

    expect-error := : | text/string arguments/List |
      result = decode.call arguments
      expect-equals 1 result.exit-code
      output := result.stdout + result.stderr
      expect (output.contains text)
      expect-not (output.contains "EXCEPTION")
    expect-error.call "not valid base64" ["hello world"]
    expect-error.call "not valid base64" [message[..41]]
    expect-error.call "Failed to decode the message" [message[..40]]
    expect-error.call "Not a system message" [base64.encode (ubjson.encode [1, 2])]
    expect-error.call "Failed to open" ["--snapshot", "$tmp-dir/none.snapshot", message]
    expect-error.call "Not a snapshot" ["--snapshot", source, message]

/** Creates the message that a device prints for an uncaught exception. */
create-message snapshot/string -> string:
  uuid := ((ArReader.from-bytes (file.read-contents snapshot)).find "uuid").contents
  frame := ['F', 0, 500]
  return base64.encode
      ubjson.encode
          ['X', "v2.0.0", "esp32", uuid, ['E', "TEST_ERROR", "message", ['S', [frame]]]]
