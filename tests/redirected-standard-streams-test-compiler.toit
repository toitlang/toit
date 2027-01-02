// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import host.directory
import host.file
import host.pipe
import system

// Tests the standard streams of the host package when they are files.

// Marked as compiler test so we get the toit.run path.
main args:
  if args[0] == "COPY":
    while data := pipe.stdin.in.read: pipe.stdout.out.write data
    pipe.stdin.close
    pipe.stderr.out.write "error\n"
  else if args[0] == "CLOSE":
    pipe.stdout.out.write "before\n"
    pipe.stdout.close
    print "after"
    pipe.stderr.out.write "still open\n"
  else:
    test args[0]

test toit-run/string:
  dir := directory.mkdtemp "/tmp/redirected-standard-streams-"
  try:
    // More than what is read at once.
    content := "0123456789\n" * 20_000
    file.write-contents --path="$dir/in" content
    run := : | name/string |
      command := [toit-run, system.program-path, name, "<", "$dir/in", ">", "$dir/out", "2>", "$dir/err"]
      exit-code := ?
      if system.platform == system.PLATFORM-WINDOWS:
        exit-code = pipe.run-program ["cmd", "/c"] + (command.map: it.replace --all "/" "\\")
      else:
        exit-code = pipe.run-program ["/bin/sh", "-c", command.join " "]
      // For debugging.
      if exit-code != 0: print (file.read-contents "$dir/err").to-string
      expect-equals 0 exit-code

    run.call "COPY"
    expect-equals content (file.read-contents "$dir/out").to-string
    expect-equals "error\n" (file.read-contents "$dir/err").to-string

    run.call "CLOSE"
    expect-equals "before\n" (file.read-contents "$dir/out").to-string
    expect-equals "still open\n" (file.read-contents "$dir/err").to-string
  finally:
    directory.rmdir --recursive --force dir
