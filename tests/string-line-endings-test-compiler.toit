// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

/**
Tests that multiline strings work the same for all line endings.

Creates the programs, since editors and Git could change the line endings of a
  checked-in file.
*/

import expect show *
import host.directory
import host.file
import host.os
import host.pipe

// The least indented line is the one that follows directly after a line ending, so
//   its first space must be counted.
PROGRAM ::= """
  main:
    x := 42
    print-lines ""\"
      a
        b
     c""\"
    print-lines ""\"
      a

      b""\"
    print-lines ""\"
      a
        \$x
       b""\"
    // Ends with a line ending, so nothing is removed.
    print-lines ""\"  a
  ""\"
    print-lines ""\"
      a\\
        b
      c
    ""\"

  print-lines str/string:
    print (str.replace --all "\\r" "\\n").to-byte-array
  """

EXPECTED ::= [
  " a\n   b\nc",
  "a\n\nb",
  "a\n  42\n b",
  "  a\n",
  "  a    b\n  c\n",
]

// Marked as compiler test so we get the toit.run path.
main args:
  toit-run := args[0]
  tmp := os.env.get "TMPDIR" or os.env.get "TEMP" or "/tmp"
  dir := directory.mkdtemp "$tmp/line-endings-"
  try:
    ["\n", "\r\n", "\r"].do: | line-ending/string |
      path := "$dir/input.toit"
      file.write-contents --path=path (PROGRAM.replace --all "\n" line-ending)
      output := pipe.backticks [toit-run, path]
      lines := output.trim.split "\n"
      expect-equals EXPECTED.size lines.size
      EXPECTED.size.repeat:
        expect-equals "$(EXPECTED[it].to-byte-array)" lines[it].trim
  finally:
    directory.rmdir --recursive dir
