// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

// The Rust ports of the primitives (verified/core/src/prims) give the same
// results as the C++ primitives on the reference cases of
// prim-reference-cases.toit. The C++ side runs twice: in format 1 (the C++
// interpreter) and in format 2 on the checked loop
// (TOIT_TRUSTED_CHECKED_LOOP=1, which calls the C++ primitives; without it a
// trusted program runs on the verified loop and calls the ports). The ports
// run --untrusted. The two C++ runs must agree on every line, the ports
// with them on every line but the NaN payload of float operations on two
// NaN operands, which differs on i686 (TWO-NAN-CASES; the result must still
// be a NaN). verified/core/tests/prim_diff.sh is the random counterpart.

import expect show *
import .sandbox-util show *

SOURCE ::= "tests/sandbox/prim-reference-cases.toit"

// Cases whose operands are two NaNs with different payloads.
TWO-NAN-CASES ::= {"f-add nan payloads", "f-add nan payloads swap"}

main args:
  run := args[0]
  format1 := lines run [SOURCE] {"TOIT_BYTECODE_FORMAT": "1", "TOIT_TRUSTED_CHECKED_LOOP": null}
  checked := lines run [SOURCE] {"TOIT_BYTECODE_FORMAT": "2", "TOIT_TRUSTED_CHECKED_LOOP": "1"}
  ports := lines run ["--untrusted", SOURCE, "--paced"] {"TOIT_BYTECODE_FORMAT": null, "TOIT_TRUSTED_CHECKED_LOOP": null}
  expect format1.size > 1900
  expect-equals "done" format1.last
  compare "format 1" format1 "checked loop" checked: false
  tolerated := 0
  compare "C++ (format 1)" format1 "ports (--untrusted)" ports: | name/string reference/string port/string |
    ok := TWO-NAN-CASES.contains name and (is-nan reference) and (is-nan port)
    if ok: tolerated++
    ok
  print "$format1.size cases: C++ and ports agree ($tolerated two-NaN payload differences tolerated)"

/// The output lines of $run with $arguments in $environment, without the
/// console prefix of a sandbox; it must exit with 0.
lines run/string arguments/List environment/Map -> List:
  result := run-process [run] + arguments --environment=environment --timeout-ms=110_000
  if result.exit-code != 0: print result.output
  expect-equals 0 result.exit-code
  output := result.output.trim
  // A sandbox's console lines start with "[sandbox <id>] " (system/services.toit).
  return (output.split "\n").map: | line/string |
    line.starts-with "[sandbox " ? line[(line.index-of "] ") + 2..] : line

/**
Compares two runs line by line; a differing line "<name> => <value>" is
  accepted if $accept is true for its name and the two values.
*/
compare name-a/string a/List name-b/string b/List [accept] -> none:
  differences := 0
  if a.size != b.size: print "$name-a: $a.size lines, $name-b: $b.size lines"
  expect-equals a.size b.size
  a.size.repeat: | i |
    if a[i] != b[i]:
      parts-a := a[i].split " => "
      parts-b := b[i].split " => "
      accepted := parts-a.size == 2 and parts-b.size == 2 and parts-a[0] == parts-b[0]
          and (accept.call parts-a[0] parts-a[1] parts-b[1])
      if not accepted:
        print "line $(i + 1): $name-a: $a[i]"
        print "line $(i + 1): $name-b: $b[i]"
        differences++
  expect-equals 0 differences

/// Whether $value is "F<bits>" of a NaN.
is-nan value/string -> bool:
  if not value.starts-with "F": return false
  bits := int.parse value[1..] --on-error=: return false
  return (float.from-bits bits).is-nan
