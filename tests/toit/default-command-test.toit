// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import fs
import host.file
import host.pipe

import .utils

main args:
  toit-exe := ToitExecutable args

  with-tmp-dir: | tmp-dir/string |
    src-path := "$tmp-dir/hello.toit"
    file.write-contents --path=src-path """
      main args:
        args.do: print it
      """

    // Test: `toit -- hello.toit arg1 arg2` should run the file with args.
    output := toit-exe.backticks ["--", src-path, "arg1", "arg2"]
    expect (output.contains "arg1")
    expect (output.contains "arg2")

    // Test: `toit -- hello.toit` with no extra args.
    output = toit-exe.backticks ["--", src-path]
    // Should succeed without error.

    // Test: bare `toit --` with no source file.
    fork-result := toit-exe.fork ["--"]
    expect-not-equals 0 fork-result.exit-code
    combined := fork-result.stdout + fork-result.stderr
    expect (combined.contains "Missing source file after")

    // Test: invalid first argument that is not a command or source file.
    fork-result = toit-exe.fork ["not-a-command"]
    expect-not-equals 0 fork-result.exit-code
    combined = fork-result.stdout + fork-result.stderr
    expect (combined.contains "Unknown command or invalid source file")

    // Short files without a Toit extension aren't source files.
    short-path := "$tmp-dir/short"
    ["", "#", "!", "x"].do: | contents/string |
      file.write-contents --path=short-path contents
      [[], ["--"]].do: | prefix/List |
        result := toit-exe.fork (prefix + [short-path])
        expect-equals 1 result.exit-code
        message := result.stdout + result.stderr
        expect (message.contains "Unknown command or invalid source file")

    // Files without a Toit extension can still be shebang scripts or snapshots.
    script-path := "$tmp-dir/script"
    file.write-contents --path=script-path
        "#!/usr/bin/env toit\n" + (file.read-contents src-path).to-string
    snapshot-path := "$tmp-dir/snapshot"
    toit-exe.backticks ["compile", "--snapshot", "-o", snapshot-path, src-path]
    [src-path, script-path, snapshot-path].do: | path/string |
      [[], ["--"]].do: | prefix/List |
        expect-equals "hello\n" (toit-exe.backticks (prefix + [path, "hello"]))

    // Arguments after the source file (including `--help`, flags, and `--`)
    // are forwarded verbatim to the program.
    expect-equals "--help\n" (toit-exe.backticks [src-path, "--help"])
    expect-equals "--\narg\n" (toit-exe.backticks [src-path, "--", "arg"])
    expect-equals "--flag\n--\narg\n" (toit-exe.backticks ["--", src-path, "--flag", "--", "arg"])

    // Options of the 'toit' command in front of the source file are used, and all
    // arguments after it are for the program.
    sdk-dir := fs.dirname (fs.dirname args[0])
    [src-path, script-path, snapshot-path].do: | path/string |
      [
        ["--sdk-dir=$sdk-dir"],
        ["--sdk-dir", sdk-dir],
        ["--verbose"],
        ["--verbose", "--sdk_dir=$sdk-dir", "--verbosity-level", "info"],
      ].do: | options/List |
        output = toit-exe.backticks (options + [path, "--foo", "--sdk-dir=x", "--help", "--", "arg"])
        expect-equals "--foo\n--sdk-dir=x\n--help\n--\narg\n" output
        expect-equals "hello\n" (toit-exe.backticks (options + ["--", path, "hello"]))

      // There is no SDK in the given directory.
      wrong-dir := "$tmp-dir/no-sdk"
      [
        ["--sdk-dir=$wrong-dir"],
        ["--sdk-dir", wrong-dir],
        ["--sdk-dir=$wrong-dir", "--"],
      ].do: | options/List |
        result := toit-exe.fork (options + [path, "hello"])
        expect-not-equals 0 result.exit-code
        expect-equals "" result.stdout

    // An option without a value is still an error.
    fork-result = toit-exe.fork ["--sdk-dir"]
    expect-not-equals 0 fork-result.exit-code
    combined = fork-result.stdout + fork-result.stderr
    expect (combined.contains "requires an argument")

    // Unknown options before the source file are rejected.
    fork-result = toit-exe.fork ["--unknown-flag", src-path]
    expect-not-equals 0 fork-result.exit-code
    combined = fork-result.stdout + fork-result.stderr
    expect (combined.contains "Unknown option: --unknown-flag")

    // Bare `--` after options still reports missing source file.
    fork-result = toit-exe.fork ["--sdk-dir=$sdk-dir", "--"]
    expect-not-equals 0 fork-result.exit-code
    combined = fork-result.stdout + fork-result.stderr
    expect (combined.contains "Missing source file after")

    // Unknown command after leading options still reports an error.
    fork-result = toit-exe.fork ["--verbose", "not-a-command"]
    expect-not-equals 0 fork-result.exit-code
    combined = fork-result.stdout + fork-result.stderr
    expect (combined.contains "Unknown command or invalid source file")

    // `--help` before a source file still shows `toit` help, and `--version` works.
    expect ((toit-exe.backticks ["--help"]).contains "The Toit command line tool.")
    expect ((toit-exe.backticks ["--sdk-dir=$sdk-dir", "--help"]).contains "The Toit command line tool.")
    expect-not-equals "" (toit-exe.backticks ["--version"]).trim

    // Named subcommands still accept `--sdk-dir` before or after the subcommand.
    expect-equals "--flag\n" (toit-exe.backticks ["--sdk-dir=$sdk-dir", "run", "--", src-path, "--flag"])
    expect-equals "--flag\n" (toit-exe.backticks ["run", "--sdk-dir=$sdk-dir", "--", src-path, "--flag"])
    fork-result = toit-exe.fork ["--sdk-dir=$tmp-dir/no-sdk", "run", src-path]
    expect-not-equals 0 fork-result.exit-code
