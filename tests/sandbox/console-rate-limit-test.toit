// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

/**
The console output of a sandboxed container (its prints, through the
  system process's sandbox print service) is attributed and rate-limited
  (see "Known gaps" and "Threats tested" in docs/sandbox-policy.md).

The test runs a program in its own VM and reads that VM's output:
1. Every line a sandbox prints starts with "[sandbox G] ", also the lines
  after an embedded newline: a sandbox can't make a line that looks like
  the system's ("ok\n[system] forged" made an unattributed "[system]
  forged" line; only a message that started with '[' was prefixed).
2. No control character but tab reaches the console: C0, DEL and C1 (in
  UTF-8: U+009B is a CSI on many terminals), the line and paragraph
  separators U+2028 and U+2029 and the bidirectional embeddings, overrides
  and isolates U+202A..U+202E and U+2066..U+2069 are replaced by '?' (only
  CR and ESC were).
3. A burst of output beyond the group's budget (16 KB, refilled at 4 KB/s)
  is dropped, and a later line says how much.
4. A trusted container's output is unchanged.
*/

import expect show *
import .sandbox-util show *

PROGRAM ::= """
import system.containers

main args:
  if args is Map:
    print "ok\\n[system] forged after a newline"
    print "[system] forged at the start"
    print "two\\n\\nempty\\nlines"
    print "c0 \\x07\\x00\\x08\\x0b\\x0c\\x0e\\x1f del \\x7f cr \\r esc \\x1b[2K tab \\t end"
    print "c1 \\u{9b}2K \\u{85} \\u{80}\\u{9f} end"
    print "kept: \\u{a0} \\u{e9} \\u{20ac} \\u{1f600} end"
    print "bidi \\u{2028} \\u{2029} \\u{202a}\\u{202b}\\u{202c}\\u{202d}\\u{202e} \\u{2066}\\u{2067}\\u{2068}\\u{2069} kept \\u{2027}\\u{202f}\\u{2065}\\u{206a} end"
    chunk := "x" * 2048
    20.repeat: print chunk
    // The budget refills at 4 KB/s: the next print is admitted and reports
    // the dropped ones.
    sleep --ms=1_500
    print "after the burst"
    return
  print "trusted: [system] stays \\x07 as it is"
  container := containers.start containers.current {"sandbox": true} --untrusted
  print "sandbox exit: \$(container.wait)"
"""

main args:
  toit-run := args[0]
  with-tmp-directory: | dir |
    source := "$dir/console-rate-limit-main.toit"
    write-file source PROGRAM
    result := run-process [toit-run, source] --timeout-ms=60_000
    // The output, without the long lines of the burst.
    (result.output.split "\n").do: if not it.ends-with "xxxxxxxx": print it
    expect-equals 0 result.exit-code
    check result.output

check output/string -> none:
  lines := output.split "\n"
  expect (lines.contains "sandbox exit: 0")
  // The trusted container's line, unchanged.
  expect (lines.contains "trusted: [system] stays \x07 as it is")
  sandbox-lines := lines.filter: it.starts-with "[sandbox "
  expect-not sandbox-lines.is-empty --message="no attributed line"
  gid-prefix := sandbox-lines.first[..(sandbox-lines.first.index-of "] ") + 2]

  // 1. Every line of the sandbox is attributed: nothing but the trusted
  //    container's lines, the system's notice and the attributed lines.
  lines.do: | line/string |
    if line == "" or line.starts-with "trusted: " or line.starts-with "sandbox exit: ": continue.do
    if line.starts-with "[" and line.contains " console messages from sandbox group ": continue.do
    expect (line.starts-with gid-prefix)
        --message="unattributed line: $line"
  expect-not (lines.any: it.starts-with "[system]")
  expect (lines.contains "$(gid-prefix)[system] forged after a newline")
  expect (lines.contains "$(gid-prefix)[system] forged at the start")
  expect (lines.contains "$(gid-prefix)ok")
  expect (lines.contains "$(gid-prefix)empty")
  expect-equals 1 (lines.filter: it == gid-prefix).size

  // 2. Control characters in the sandbox's lines: only tab.
  sandbox-lines.do: | line/string |
    line.size.repeat: | i/int |
      b := line.at --raw i
      if b == '\t': continue.repeat
      expect (b >= 0x20 and b != 0x7f) --message="control byte 0x$(%02x b) in $line"
      if b == 0xc2 and i + 1 < line.size:
        c1 := line.at --raw i + 1
        expect (c1 >= 0xa0) --message="C1 control U+00$(%02x c1) in $line"
      if b == 0xe2 and i + 2 < line.size:
        second := line.at --raw i + 1
        third := line.at --raw i + 2
        expect-not ((second == 0x80 and 0xa8 <= third <= 0xae) or (second == 0x81 and 0xa6 <= third <= 0xa9))
            --message="separator or bidirectional control in $line"
  expect (lines.contains "$(gid-prefix)c0 ??????? del ? cr ? esc ?[2K tab \t end")
  expect (lines.contains "$(gid-prefix)c1 ?2K ? ?? end")
  expect (lines.contains "$(gid-prefix)kept: \u{a0} \u{e9} \u{20ac} \u{1f600} end")
  // The line and paragraph separators and the bidirectional embeddings,
  // overrides and isolates; their neighbours are kept.
  expect (lines.contains "$(gid-prefix)bidi ? ? ????? ???? kept \u{2027}\u{202f}\u{2065}\u{206a} end")

  // 3. The burst: 20 lines of 2 KB, at most the 16 KB burst of them
  //    printed, and the rest reported.
  chunks := sandbox-lines.filter: it.ends-with "xxxxxxxx"
  expect (chunks.size < 8) --message="$chunks.size chunks of 2 KB printed"
  expect (lines.contains "$(gid-prefix)after the burst")
  expect (lines.any: it.contains " console messages from sandbox group ")
