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
import monitor

import .programs

/**
The arguments for 'toit compile'.

Asserts are off, because they would be another difference between the modes.
*/
MODES ::= {
  "O0": ["-O0", "--no-enable-asserts"],
  "O1": ["-O1", "--no-enable-asserts"],
  "O2": ["-O2", "--no-enable-asserts"],
  "native": ["--native", "-O2", "--no-enable-asserts"],
}
DEFAULT-MODES ::= ["O0", "O2"]

/** Some tests expect arguments. */
ARGUMENTS ::= ["foo", "bar", "gee"]

/** These depend on how they are compiled, or on servers on the internet. */
SKIPPED-TESTS ::= {
  "bytes-allocated-test.toit",         // Optimized code allocates less.
  "max-heap-size-test.toit",           // Prints how much fits in a small heap.
  "message-encoding-size-test.toit",   // Prints timings.
  "mixin-object-methods-test.toit",    // Prints the id of a class.
  "monitor-oom-test.toit",             // Prints how often it ran out of stack.
  "program-name-test.toit",            // Prints the name of the executable.
  "program-path-test.toit",            // Prints the path of the executable.
  "rpc-reply-oom-test.toit",           // Prints the id of the program.
  "rpc-test.toit",                     // Prints timings.
  "tls-client-cert-test.toit",         // Uses the internet.
  "tls-global-cert-simple-test.toit",  // Uses the internet.
  "tls-resume-session-test.toit",      // Uses the internet.
  "tls-system-cert-test.toit",         // Uses the internet.
  "tls-ubuntu-test.toit",              // Uses the internet.
}

COMPILE-TIMEOUT ::= Duration --s=400
RUN-TIMEOUT ::= Duration --s=150

/** Longer lines and exceptions are cut off when they are printed. */
MAX-DETAILS ::= 200

/** How a comparison can end. */
SAME ::= "same"
/** Behaves differently each time, for example because it prints timings. */
UNSTABLE ::= "unstable"
/** Runs until it is stopped in all of the modes. */
TIMEOUT ::= "timeout"
/** Doesn't compile in any of the modes. */
INVALID ::= "invalid"
/** Depends on the mode, or crashes. */
PROBLEM ::= "problem"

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
      cli.Command "files"
          --help="Compares some programs."
          --rest=[cli.Option "file" --type="file" --multi --required]
          --run=:: compare-files it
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

compare-files invocation/cli.Invocation -> none:
  compare-all invocation invocation["file"]:: | comparer/Comparer path/string |
    comparer.compare path

compare-random invocation/cli.Invocation -> none:
  first/int := invocation["first"]
  last/int := invocation["last"]
  if last < first: invocation.cli.ui.abort "The last seed is before the first."
  seeds := List (last - first + 1): first + it
  if invocation["print"]:
    seeds.do: print (generate it)
    return
  // The programs are valid, and always end in the same way.
  compare-all invocation seeds --only-same:: | comparer/Comparer seed/int |
    with-tmp-directory: | tmp/string |
      path := fs.join tmp "random-$(seed).toit"
      file.write-contents --path=path (generate seed)
      comparer.compare path

/**
Calls $compare with a $Comparer and each of the $items, and prints the results.

Names all items that aren't the same in all modes. Exits with an error if one of
  them is a problem. If $only-same is set, then all of them are problems.
*/
compare-all invocation/cli.Invocation items/List --only-same/bool=false compare/Lambda -> none:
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
      outcome/Outcome := compare.call comparer item
      counts.update outcome.kind --init=0: it + 1
      if outcome.kind != SAME: print "$item: $outcome"
  Task.group (List jobs: worker)

  summary := []
  counts.do: | kind/string count/int | summary.add "$count $kind"
  print (summary.join ", ")
  same := counts.get SAME --if-absent=: 0
  if (counts.contains PROBLEM) or (only-same and same < items.size): exit 1
  // If most programs don't compile, then the problem is the SDK.
  invalid := counts.get INVALID --if-absent=: 0
  if invalid * 2 > items.size: ui.abort "Most of the programs don't compile."

/** The result of comparing a program. */
class Outcome:
  /** One of $SAME, $UNSTABLE, $TIMEOUT, $INVALID, and $PROBLEM. */
  kind/string
  details/string?

  constructor .kind .details=null:

  stringify -> string:
    return details ? "$kind: $details" : kind

/** Compiles programs in different modes and compares what they do. */
class Comparer:
  toit_/string
  modes_/List

  constructor .toit_ .modes_:

  /** Compares the program at the $path. */
  compare path/string -> Outcome:
    with-tmp-directory: | tmp/string |
      return compare_ path tmp
    unreachable

  compare_ path/string tmp/string -> Outcome:
    executables := {:}
    error := ""
    modes_.do: | mode/string |
      executable := fs.join tmp mode
      compiled := run toit_ (["compile"] + MODES[mode] + ["-o", executable, path]) --timeout=COMPILE-TIMEOUT
      if compiled.is-timeout or compiled.is-crash:
        return Outcome PROBLEM "the compiler ends with $compiled.exit for $mode"
      if compiled.is-success: executables[mode] = executable
      else: error = compiled.first-error
    if executables.is-empty: return Outcome INVALID error
    if executables.size != modes_.size:
      return Outcome PROBLEM "only compiles with $(executables.keys.join ", "): $error"

    first/string := modes_.first
    expected := run-program_ executables[first]
    if expected.is-crash: return Outcome PROBLEM "$expected.exit with $first"
    outcome := Outcome (expected.is-timeout ? TIMEOUT : SAME)
    modes_[1..].do: | mode/string |
      actual := run-program_ executables[mode]
      difference := describe-difference_ actual mode expected first
      if difference:
        if actual.is-crash: return Outcome PROBLEM difference
        // It is only a problem if it isn't just different this time.
        if (run-program_ executables[first]).is-same-as expected and
            not (run-program_ executables[mode]).is-same-as expected:
          return Outcome PROBLEM difference
        outcome = Outcome UNSTABLE difference
    return outcome

  run-program_ executable/string -> Result:
    return run executable ARGUMENTS --timeout=RUN-TIMEOUT

  /** Describes how the results differ, or returns null if they are the same. */
  describe-difference_ actual/Result mode/string expected/Result first/string -> string?:
    if actual.exit != expected.exit:
      return "$actual.exit with $mode, but $expected.exit with $first"
    if actual.exception != expected.exception:
      return "throws '$actual.exception' with $mode, but '$expected.exception' with $first"
    if actual.output == expected.output: return null
    actual-lines := actual.output.to-string-non-throwing.split "\n"
    expected-lines := expected.output.to-string-non-throwing.split "\n"
    last := (min actual-lines.size expected-lines.size) - 1
    line := 0
    while line <= last and actual-lines[line] == expected-lines[line]: line++
    get := : | lines/List | line < lines.size ? "'$(shorten lines[line])'" : "missing"
    return "line $(line + 1) is $(get.call actual-lines) with $mode, but $(get.call expected-lines) with $first"

/** How a program exited, and what it printed. */
class Result:
  static TIMEOUT_ ::= "timeout"
  static SUCCESS_ ::= "exit code 0"
  static SIGNAL_ ::= "signal "

  exit/string
  output/ByteArray
  errors/ByteArray

  constructor .exit .output .errors:

  constructor.timeout:
    return Result TIMEOUT_ #[] #[]

  constructor.signal signal/int output/ByteArray errors/ByteArray:
    return Result "$SIGNAL_$signal" output errors

  is-success -> bool: return exit == SUCCESS_
  is-timeout -> bool: return exit == TIMEOUT_
  is-crash -> bool: return exit.starts-with SIGNAL_

  is-same-as other/Result -> bool:
    return exit == other.exit and exception == other.exception and output == other.output

  /**
  The last exception that was printed, or the empty string.

  Leaves out the stack trace, because it depends on the optimizations.
  */
  exception -> string:
    lines := errors.to-string-non-throwing.split "\n"
    start := lines.index-of --last "EXCEPTION error. "
    if start < 0: return ""
    message := []
    for i := start + 1; i < lines.size and not lines[i].starts-with "  0: "; i++: message.add lines[i]
    return shorten (message.join " ").trim

  /** The first error that the compiler printed, or the empty string. */
  first-error -> string:
    lines := (output + errors).to-string-non-throwing.split "\n"
    lines.do: if it.contains "error:": return shorten it
    return ""

/** Returns the $text, or the start of it if it is long. */
shorten text/string -> string:
  if text.size <= MAX-DETAILS: return text
  end := MAX-DETAILS
  // Don't cut a character in two.
  while not text[end]: end--
  return "$text[..end]..."

/** Runs a program without any input, and kills it after the $timeout. */
run command/string arguments/List --timeout/Duration -> Result:
  process := pipe.fork command ([command] + arguments) --create-stdin --create-stdout --create-stderr
  errors := monitor.Latch
  // A full pipe would block the program.
  reader := task --background::
    bytes := #[]
    catch: bytes = process.stderr.in.read-all or #[]
    errors.set bytes
  try:
    process.stdin.close
    error := catch --unwind=(: it != DEADLINE-EXCEEDED-ERROR):
      with-timeout timeout:
        output := process.stdout.in.read-all or #[]
        process.wait
        if process.exit-signal: return Result.signal process.exit-signal output errors.get
        return Result "exit code $process.exit-code" output errors.get
    process.kill --wait --hard-after-ms=0
    return Result.timeout
  finally:
    reader.cancel
    process.stdout.close
    process.stderr.close

/** Calls the $block with a new directory, and deletes it afterwards. */
with-tmp-directory [block] -> any:
  tmp := directory.mkdtemp "/tmp/toit-compare-"
  try:
    return block.call tmp
  finally:
    directory.rmdir --recursive --force tmp
