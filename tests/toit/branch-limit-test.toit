// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import host.file

import .utils

// The offsets of branches are encoded in 16 bits. The compiler must report an
// error if a method is too big for them, instead of generating wrong code.

main args:
  toit-exe := ToitExecutable args
  with-tmp-dir: | tmp-dir/string |
    // The branch around the statements fits.
    result := run toit-exe tmp-dir --before="if x == 1:" --count=5_000
    expect-equals 0 result.exit-code
    expect-equals "done" result.stdout.trim

    ["-O0", "-O1", "-O2"].do: | flag/string |
      // A forward branch that is too long.
      result = run toit-exe tmp-dir --flag=flag --before="if x == 1:" --count=15_000
      expect-too-big result

      // A loop that is too long.
      result = run toit-exe tmp-dir --flag=flag --before="while x == 1:" --count=15_000
      expect-too-big result

      // Loops can be at any position in a method, also when profiling.
      result = run toit-exe tmp-dir --flag=flag --count=15_000 --after=[
        "  sum := 0",
        "  Profiler.install false",
        "  Profiler.start",
        "  for i := 0; i < 1_000_000; i++: sum += i",
        "  Profiler.stop",
        "  print sum",
      ]
      expect-equals 0 result.exit-code
      expect-equals "499999500000\ndone" (result.stdout.trim.replace --all "\r\n" "\n")

expect-too-big result/ForkResult:
  expect-equals 1 result.exit-code
  expect (result.stderr.contains "Too much code in one method")

run toit-exe/ToitExecutable tmp-dir/string --count/int -> ForkResult
    --before/string?=null
    --after/List=[]
    --flag/string="-O1":
  lines := [
    "main args:",
    "  x := args.size",
  ]
  if before: lines.add "  $before"
  indentation := before ? "    " : "  "
  count.repeat: lines.add "$(indentation)foo x"
  lines.add-all after
  lines.add "  print \"done\""
  lines.add "foo x: return x"
  path := "$tmp-dir/big.toit"
  file.write-contents --path=path (lines.join "\n")
  return toit-exe.fork ["run", flag, path]
