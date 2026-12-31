// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import host.directory
import host.file
import host.pipe

// Tests how the package locks of programs are merged when the programs are
// combined with a system program.

main args:
  compiler := args[1]
  runner := args[2]
  system := args[3]
  system-root := args[4]

  tmp-dir := directory.mkdtemp "/tmp/toit-lock-test-"
  try:
    write-file := : | path/string content/string |
      directory.mkdir --recursive "$tmp-dir/$(path[..path.index-of --last "/"])"
      file.write-contents content --path="$tmp-dir/$path"

    // Combines the programs and returns their output, or the error output of the compiler.
    run := : | programs/List |
      snapshot := "$tmp-dir/out.snapshot"
      if file.is-file snapshot: file.delete snapshot
      arguments := [compiler, "--system-root", system-root]
      programs.do: arguments.add-all ["--combine", it == system ? system : "$tmp-dir/$it"]
      arguments.add-all ["-w", snapshot, system]
      process := pipe.fork --use-path --create-stdout arguments[0] arguments
      output := process.stdout.in.read-all.to-string
      if (pipe.exit-code process.wait) != 0: continue.run output
      lines := (pipe.backticks runner snapshot).trim.split "\n"
      ((lines.map: it.trim).sort).join ","

    // Programs can import files outside the folder of the program and its lock
    // file, like they can when they aren't combined.
    write-file.call "dots/src/plain.toit" "plain: return 42\n"
    write-file.call "dots/tests/app.toit" "import ..src.plain\nmain: print plain\n"
    expect-equals "42" (run.call ["dots/tests/app.toit"])
    write-file.call "dots/tests/package.lock" "sdk: ^1.0.0\n"
    expect-equals "42" (run.call ["dots/tests/app.toit"])

    // The SDK constraints of the programs are checked.
    write-file.call "new/app.toit" "main: print 1\n"
    write-file.call "new/package.lock" "sdk: ^99.0.0\n"
    expect ((run.call ["new/app.toit"]).contains "SDK constraint")
    expect ((run.call ["dots/tests/app.toit", "new/app.toit"]).contains "SDK constraint")

    // Two programs that use the package at the same path share it. The lock
    // files don't have to use the same ids for the packages.
    write-file.call "lib/src/lib.toit" "import dep\nname: return \"lib-\$dep.name\"\n"
    write-file.call "dep1/src/dep.toit" "name: return \"dep1\"\n"
    write-file.call "dep2/src/dep.toit" "name: return \"dep2\"\n"
    lock := : | lib-id/string dep/string |
      """
      prefixes:
        lib: $lib-id
      packages:
        $lib-id:
          path: ../lib
          prefixes:
            dep: the-dep
        the-dep:
          path: ../$dep
      """
    app := : | name/string | "import lib\nmain: print \"$name \$lib.name\"\n"
    write-file.call "p1/app.toit" (app.call "p1")
    write-file.call "p1/package.lock" (lock.call "x" "dep1")
    write-file.call "p2/app.toit" (app.call "p2")
    write-file.call "p2/package.lock" (lock.call "y" "dep1")
    expect-equals "p1 lib-dep1,p2 lib-dep1" (run.call ["p1/app.toit", "p2/app.toit"])

    // Two programs in the same folder.
    write-file.call "p1/other.toit" (app.call "other")
    expect-equals "other lib-dep1,p1 lib-dep1" (run.call ["p1/app.toit", "p1/other.toit"])

    // The package is only compiled once, so it can't have two dependencies.
    write-file.call "p3/app.toit" (app.call "p3")
    write-file.call "p3/package.lock" (lock.call "x" "dep2")
    expect-equals "p3 lib-dep2" (run.call ["p3/app.toit"])
    expect ((run.call ["p1/app.toit", "p3/app.toit"]).contains "different packages for the prefix 'dep'")

    expect ((run.call ["p1/app.toit", "p1/app.toit"]).contains "more than once")
    // The system program is already in there.
    expect ((run.call [system]).contains "more than once")
  finally:
    directory.rmdir --recursive tmp-dir
