// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import host.directory
import host.file
import host.pipe
import system
import .util show EnvelopeTest with-test

/**
Tests that changing an envelope either succeeds or leaves the old one alone.
*/
main args:
  with-test args: | test/EnvelopeTest |
    dir := "$test.tmp-dir/envelopes"
    directory.mkdir dir
    envelope := "$dir/test.envelope"
    file.copy --source=test.envelope --target=envelope
    original := file.read-contents envelope

    set-property := [
      test.toit-bin, "tool", "firmware", "-e", envelope, "property", "set", "foo", "1234",
    ]

    if system.platform != system.PLATFORM-WINDOWS:
      // With a limit for the size of files, writing the envelope fails like it
      // does on a full disk.
      ["trap '' XFSZ;", ""].do: | trap/string |
        blocks := original.size / 2 / 512
        script := "$trap ulimit -c 0; ulimit -f $blocks; \"\$@\""
        exit-code := pipe.run-program (["sh", "-c", script, "sh"] + set-property)
        expect-not-equals 0 exit-code
        expect-equals original (file.read-contents envelope)

      // Without the trap, the signal kills the program, and it can't clean up.
      (list-directory dir).do: | name/string |
        if name != "test.envelope": file.delete "$dir/$name"

      // Links and permissions survive.
      file.chmod envelope 0b110_000_000
      link := "$dir/link.envelope"
      file.link --source=link --target="test.envelope"
      set-property[4] = link
      expect-equals 0 (pipe.run-program set-property)
      expect-equals file.SYMBOLIC-LINK (file.stat --no-follow-links link)[file.ST-TYPE]
      expect-equals 0b110_000_000 ((file.stat envelope)[file.ST-MODE] & 0b111_111_111)
      expect-equals ["link.envelope", "test.envelope"] (list-directory dir).sort
      file.delete link
      set-property[4] = envelope
    else:
      expect-equals 0 (pipe.run-program set-property)

    output := pipe.backticks [test.toit-bin, "tool", "firmware", "-e", envelope, "property", "get", "foo"]
    expect-equals "1234" output.trim
    expect-equals ["test.envelope"] (list-directory dir)

list-directory path/string -> List:
  result := []
  stream := directory.DirectoryStream path
  try:
    while name := stream.next: result.add name
  finally:
    stream.close
  return result
