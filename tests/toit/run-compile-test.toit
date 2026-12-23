// Copyright (C) 2024 Toitware ApS.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import host.directory
import host.file
import host.pipe
import system

import .utils

main args:
  toit-exe := ToitExecutable args

  with-tmp-dir: | tmp-dir/string |
    src-path := "$tmp-dir/hello.toit"
    file.write-contents --path=src-path """
      main: print "hello world"
      """
    output := toit-exe.backticks ["run", src-path]
    expect (output.contains "hello world")

    hello-executable := "$tmp-dir/hello"
    toit-exe.backticks ["compile", "-o", hello-executable, src-path]
    expect (file.is-file hello-executable)

    hello-snapshot := "$tmp-dir/hello.snapshot"
    toit-exe.backticks ["compile", "-o", hello-snapshot, "--snapshot", src-path]

    toit-exe.backticks ["run", hello-snapshot]
    expect (output.contains "hello world")

    fork-result := toit-exe.fork ["run", "-O2", hello-snapshot]
    expect-equals 1 fork-result.exit-code
    // Something like "Error: Cannot set optimization level for snapshots"
    expect (fork-result.stdout.contains "optimization level")

    non-existing := "$tmp-dir/non-existing.toit"
    exception := catch: toit-exe.backticks ["run", non-existing]
    expect (exception.contains "exited with status 1")
    exception = catch: toit-exe.backticks ["compile", "-o", hello-executable, non-existing]
    expect (exception.contains "exited with status 1")

    // A snapshot can be compiled to an executable, or to another snapshot.
    from-snapshot := "$tmp-dir/from-snapshot"
    if system.platform == system.PLATFORM-WINDOWS: from-snapshot += ".exe"
    toit-exe.backticks ["compile", "-o", from-snapshot, hello-snapshot]
    expect (file.is-file from-snapshot)
    expect-equals "hello world" (pipe.backticks [from-snapshot]).trim

    stripped-snapshot := "$tmp-dir/stripped.snapshot"
    toit-exe.backticks ["compile", "--snapshot", "--strip", "-o", stripped-snapshot, hello-snapshot]
    expect (file.size stripped-snapshot) < (file.size hello-snapshot)
    output = toit-exe.backticks ["run", stripped-snapshot]
    expect (output.contains "hello world")

    test-project-root toit-exe tmp-dir

test-project-root toit-exe/ToitExecutable tmp-dir/string:
  project-root := "$tmp-dir/project"
  directory.mkdir --recursive "$project-root/foo/src"
  file.write-contents --path="$project-root/foo/src/foo.toit" """
    say-hi: print "hi from foo"
    """
  file.write-contents --path="$project-root/package.lock" """
    prefixes:
      foo: foo
    packages:
      foo:
        path: foo
    """
  // The program is outside of the project.
  program := "$tmp-dir/uses-foo.toit"
  file.write-contents --path=program """
    import foo
    main: foo.say-hi
    """

  expect-equals 1 (toit-exe.fork ["run", program]).exit-code

  output := toit-exe.backticks ["run", "--project-root", project-root, program]
  expect-equals "hi from foo" output.trim

  toit-exe.backticks ["analyze", "--project-root", project-root, program]

  snapshot := "$tmp-dir/uses-foo.snapshot"
  toit-exe.backticks ["compile", "--project-root", project-root, "--snapshot", "-o", snapshot, program]
  output = toit-exe.backticks ["run", snapshot]
  expect-equals "hi from foo" output.trim
