// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

/**
Checks that programs behave the same no matter how they are compiled.

See README.md.
*/

import cli
import fs
import host.directory
import host.file
import host.pipe

import .programs

/**
The arguments for 'toit compile'.

Asserts are off, because the optimization level must be the only difference.
*/
MODES ::= {
  "O0": ["-O0", "--no-enable-asserts"],
  "O1": ["-O1", "--no-enable-asserts"],
  "O2": ["-O2", "--no-enable-asserts"],
}
DEFAULT-MODES ::= ["O0", "O2"]

/** Some tests expect arguments. */
ARGUMENTS ::= ["foo", "bar", "gee"]

/** These depend on how they are compiled. */
SKIPPED-TESTS ::= {
  "bytes-allocated-test.toit",      // Optimized code allocates less.
  "mixin-object-methods-test.toit", // Prints the id of a class.
  "program-name-test.toit",         // Prints the name of the executable.
  "program-path-test.toit",         // Prints the path of the executable.
  "rpc-reply-oom-test.toit",        // Prints the id of the program.
  "rpc-test.toit",                  // Prints timings.
}

COMPILE-TIMEOUT ::= Duration --s=400
RUN-TIMEOUT ::= Duration --s=150

// The results that aren't errors.
SAME ::= "same"
/** Prints something else each time, like timings. */
UNSTABLE ::= "unstable"
/** Doesn't compile in any of the modes. */
INVALID ::= "invalid"

main arguments:
  command := cli.Command "compare"
      --help="Checks that programs behave the same no matter how they are compiled."
      --options=[
        cli.Option "sdk" --default="build/host/sdk" --help="The folder of the SDK.",
        cli.OptionEnum "modes" MODES.keys --multi --split-commas
            --help="What to compare. The default is $(DEFAULT-MODES.join ",").",
        cli.OptionInt "jobs" --default=6 --help="How many programs to run at a time.",
      ]
  command.add
      cli.Command "tests"
          --help="Compares the tests in some folders."
          --rest=[cli.Option "folder" --multi --required]
          --run=:: compare-tests it
  command.add
      cli.Command "random"
          --help="Compares random programs."
          --options=[cli.Flag "print" --help="Only print the programs."]
          --rest=[
            cli.OptionInt "first" --required --help="The first seed.",
            cli.OptionInt "last" --required --help="The last seed.",
          ]
          --run=:: compare-random it
  command.run arguments

compare-tests invocation/cli.Invocation -> none:
  paths := []
  invocation["folder"].do: | folder/string |
    names := []
    stream := directory.DirectoryStream folder
    try:
      while name := stream.next:
        if (name.ends-with "-test.toit") and not SKIPPED-TESTS.contains name: names.add name
    finally:
      stream.close
    names.sort --in-place
    names.do: paths.add (fs.join folder it)
  compare-all invocation paths:: | comparer/Comparer path/string |
    comparer.compare path

compare-random invocation/cli.Invocation -> none:
  first/int := invocation["first"]
  last/int := invocation["last"]
  if last < first: invocation.cli.ui.abort "The last seed is before the first."
  seeds := List (last - first + 1): first + it
  if invocation["print"]:
    seeds.do: print (generate it)
    return
  compare-all invocation seeds:: | comparer/Comparer seed/int |
    with-tmp-directory: | tmp/string |
      path := fs.join tmp "random-$(seed).toit"
      file.write-contents --path=path (generate seed)
      comparer.compare path

/**
Calls $compare with a $Comparer and each of the $items, and prints the results.

Exits with an error if a program doesn't behave the same in all modes, or if
  none of them compile.
*/
compare-all invocation/cli.Invocation items/List compare/Lambda -> none:
  ui := invocation.cli.ui
  modes/List := invocation["modes"]
  if modes.is-empty: modes = DEFAULT-MODES
  if modes.size < 2: ui.abort "At least two modes are needed."
  jobs/int := invocation["jobs"]
  if jobs < 1: ui.abort "At least one job is needed."
  if items.is-empty: ui.abort "There is nothing to compare."
  toit := fs.join invocation["sdk"] "bin" "toit"
  if not file.is-file toit: ui.abort "There is no '$toit'."
  comparer := Comparer toit modes

  counts := {:}
  next := 0
  worker := ::
    while next < items.size:
      item := items[next++]
      result/string := compare.call comparer item
      is-good := result == SAME or result == UNSTABLE or result == INVALID
      if not is-good: print "$item: $result"
      counts.update (is-good ? result : "different") --init=0: it + 1
  Task.group (List jobs: worker)

  summary := []
  counts.do: | result/string count/int | summary.add "$count $result"
  print (summary.join ", ")
  if counts.contains "different": exit 1
  // If nothing compiles, then the problem is most likely the SDK.
  if (counts.get INVALID) == items.size: ui.abort "None of the programs compile."

/** Compiles programs in different modes and compares what they do. */
class Comparer:
  toit_/string
  modes_/List

  constructor .toit_ .modes_:

  /** Compares the program at the $path and describes the result. */
  compare path/string -> string:
    with-tmp-directory: | tmp/string |
      return compare_ path tmp
    unreachable

  compare_ path/string tmp/string -> string:
    executables := {:}
    modes_.do: | mode/string |
      executable := fs.join tmp mode
      compiled := run toit_ (["compile"] + MODES[mode] + ["-o", executable, path]) --timeout=COMPILE-TIMEOUT
      if compiled.is-timeout: return "timeout when compiling with $mode"
      if compiled.is-success: executables[mode] = executable
    if executables.is-empty: return INVALID
    if executables.size != modes_.size: return "only compiles with $(executables.keys.join ", ")"

    result := SAME
    first/string := modes_.first
    expected := run executables[first] ARGUMENTS --timeout=RUN-TIMEOUT
    modes_[1..].do: | mode/string |
      actual := run executables[mode] ARGUMENTS --timeout=RUN-TIMEOUT
      if actual.exit != expected.exit:
        return "$actual.exit with $mode, but $expected.exit with $first"
      if actual.output != expected.output:
        again := run executables[first] ARGUMENTS --timeout=RUN-TIMEOUT
        if again.output == expected.output:
          return "prints something else with $mode than with $first"
        result = UNSTABLE
    return result

/** How a program exited, and what it printed. */
class Result:
  static TIMEOUT_ ::= "timeout"
  static SUCCESS_ ::= "exit code 0"

  exit/string
  output/ByteArray

  constructor .exit .output:

  is-success -> bool: return exit == SUCCESS_
  is-timeout -> bool: return exit == TIMEOUT_

/** Runs a program without any input, and kills it after the $timeout. */
run command/string arguments/List --timeout/Duration -> Result:
  process := pipe.fork command ([command] + arguments) --create-stdin --create-stdout --create-stderr
  // A full pipe would block the program.
  drainer := task --background:: catch: process.stderr.in.drain
  try:
    process.stdin.close
    error := catch --unwind=(: it != DEADLINE-EXCEEDED-ERROR):
      with-timeout timeout:
        output := process.stdout.in.read-all or #[]
        process.wait
        exit := process.exit-signal
            ? "signal $process.exit-signal"
            : "exit code $process.exit-code"
        return Result exit output
    process.kill --wait --hard-after-ms=0
    return Result Result.TIMEOUT_ #[]
  finally:
    drainer.cancel
    process.stdout.close
    process.stderr.close

/** Calls the $block with a new directory, and deletes it afterwards. */
with-tmp-directory [block] -> any:
  tmp := directory.mkdtemp "/tmp/toit-compare-"
  try:
    return block.call tmp
  finally:
    directory.rmdir --recursive --force tmp
