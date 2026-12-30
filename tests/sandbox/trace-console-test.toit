// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

/**
The stack trace of a sandboxed container reaches the host's console as on a
  device: the system's fixed text and the trace message in base64, never
  decoded in the system process (see "Not attributed: a sandbox's traces"
  in docs/sandbox-policy.md).

Before, the host decoded a sandbox's trace in the system process and wrote
  the text to stderr as it was: an exception whose text the sandbox chose
  put an unattributed "[system] forged line", a raw ESC sequence, a BEL and
  a CR on the console. And the decoder isn't bounded for a trace message
  the sandbox forged.

The test runs, each in its own VM:
1. `toit.run --untrusted` of a program that throws such a text: every line
  of the output is attributed ("[sandbox G] ") or the system's fixed text,
  no ESC, BEL or CR byte reaches the console, and the base64 line carries
  the trace with the exception's text.
2. The same from a sandbox that a trusted program starts from its own image
  (containers.start --untrusted).
3. The program run trusted: its trace is decoded and printed as before.
4. tests/sandbox/cli/uncaught-main.toit (a denied primitive, uncaught) run
  untrusted: the error's name is in the base64 trace, not on the console.
5. A trusted container that a trusted program starts: its trace is decoded
  (only traces of the system process and of known containers that aren't
  sandboxed are; a group without a container gets the device's format).
*/

import expect show *
import .sandbox-util show *

FORGED-SOURCE ::= "boom\\n[system] forged line\\x1b[31m red \\x07bell\\r[sandbox 99] other"
FORGED ::= "boom\n[system] forged line\x1b[31m red \x07bell\r[sandbox 99] other"

FORGE ::= """
main:
  print "before"
  throw "$FORGED-SOURCE"
"""

LAUNCHER ::= """
import system.containers

main args:
  if args is Map:
    print (args.contains "trusted" ? "trusted before" : "sandbox before")
    throw "$FORGED-SOURCE"
  if args.contains "trusted":
    container := containers.start containers.current {"trusted": true}
    container.wait
    return
  container := containers.start containers.current {"sandbox": true} --untrusted
  print "sandbox exit: \$(container.wait)"
"""

// The lines of system/containers.toit's trace-using-print.
FIXED-LINES ::= [
  "----",
  "Received a Toit system message. Executing the command below will",
  "make it human readable:",
]

main args:
  toit-run := args[0]
  with-tmp-directory: | dir |
    forge := "$dir/trace-forge.toit"
    write-file forge FORGE
    launcher := "$dir/trace-launcher.toit"
    write-file launcher LAUNCHER

    // 1. toit.run --untrusted.
    result := run-process [toit-run, "--untrusted", forge] --timeout-ms=60_000
    print result.output
    expect-equals 1 result.exit-code
    check-sandbox-output result.output --allowed=[]
    expect (result.output.contains "[sandbox 2] before\n")

    // 2. A sandbox started by a trusted program.
    result = run-process [toit-run, launcher] --timeout-ms=60_000
    print result.output
    expect-equals 0 result.exit-code
    expect (result.output.contains "sandbox exit: 1\n")
    check-sandbox-output result.output --allowed=["sandbox exit: 1"]
    expect (result.lines.contains "sandbox before")

    // 3. Trusted: decoded, the text as the program wrote it.
    result = run-process [toit-run, forge] --timeout-ms=60_000
    print result.output
    expect-equals 1 result.exit-code
    expect (result.output.contains "before\nEXCEPTION error. \n$FORGED\n")
    expect (result.output.contains "main ")
    expect-not (result.output.contains "jag decode ")

    // 4. A denied primitive's uncaught error (the CLI test "uncaught"
    //    checks the exit code and the base64 line): its name is in the
    //    trace.
    result = run-process [toit-run, "--untrusted", "tests/sandbox/cli/uncaught-main.toit"] --timeout-ms=60_000
    print result.output
    expect-equals 1 result.exit-code
    expect-not (result.output.contains "PERMISSION_DENIED")
    expect ((with-traces result.output).contains "PERMISSION_DENIED")

    // 5. A trusted container started by a trusted program: decoded. (Its
    //    image, the program's, is run-critical: its failure ends the
    //    system with exit code 1.)
    result = run-process [toit-run, launcher, "trusted"] --timeout-ms=60_000
    print result.output
    expect-equals 1 result.exit-code
    expect (result.output.contains "trusted before\nEXCEPTION error. \n$FORGED\n")
    expect-not (result.output.contains "jag decode ")

/**
Checks the output of a VM in which a sandbox threw $FORGED: every line is
  attributed to a sandbox, the system's fixed text, one of $allowed (lines
  of the trusted launcher) or empty; no ESC, BEL or CR byte; and the
  base64 line decodes to a trace message with the exception's text.
*/
check-sandbox-output output/string --allowed/List -> none:
  expect-not (output.contains "\x1b") --message="ESC on the console"
  expect-not (output.contains "\x07") --message="BEL on the console"
  expect-not (output.contains "\r") --message="CR on the console"
  traces := []
  (output.split "\n").do: | line/string |
    if line == "" or line.starts-with "[sandbox " or FIXED-LINES.contains line or allowed.contains line:
      continue.do
    expect (line.starts-with "jag decode ") --message="unattributed line: $line"
    text := line["jag decode ".size..]
    text.do: | c/int |
      expect ('A' <= c <= 'Z' or 'a' <= c <= 'z' or '0' <= c <= '9' or c == '+' or c == '/' or c == '=')
          --message="not base64: $line"
    traces.add text
  expect-equals 1 traces.size
  // The trace message (UBJSON) has the exception's text as the program
  // wrote it: the user decodes it with `jag decode`.
  expect ((with-traces output).contains FORGED)
