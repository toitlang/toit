// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import host.directory
import host.file
import host.pipe
import monitor
import system

// Marked as compiler test so we get the toit.run path across Linux, macOS,
// and Windows.
main args:
  if args[0] == "ECHO-STDIN":
    child-echo-stdin
    return
  if args[0] == "WRITE-OUT-AND-ERR":
    child-write-out-and-err
    return
  if args[0] == "WRITE-TAG":
    child-write-tag args[1]
    return
  if args[0] == "REDIRECT-STDERR-TO-STDOUT":
    child-redirect-stderr-to-stdout args[1]
    return
  if args[0] == "WRITE-FD3":
    child-write-fd3
    return
  if args[0] == "LOW-FDS":
    child-low-fds args[1]
    return

  toit-run := args[0]
  test-fork2-backwards-compat toit-run
  test-wrong-object-type toit-run

  tmp-dir := directory.mkdtemp "/tmp/pipe-fork3-test-"
  try:
    test-file-borrow-semantics toit-run tmp-dir
    test-shared-file-stdout-stderr toit-run tmp-dir
    test-shared-pipe-stdout-stderr toit-run
    test-stderr-to-stdout toit-run
    if system.platform != system.PLATFORM-WINDOWS:
      test-posix-failed-fork-no-fd-leak tmp-dir
      test-posix-fd3-borrow toit-run tmp-dir
      test-posix-low-fds toit-run
  finally:
    directory.rmdir --recursive tmp-dir

// --- Child entry points ---

child-echo-stdin:
  data := pipe.stdin.in.read-all
  if data: pipe.stdout.out.write data

child-write-out-and-err:
  // Use synchronous stdout/stderr writes so ordering is deterministic across
  // POSIX and Windows (including when stdout/stderr are pipes).
  write-on-stdout_ "from-stdout|" false
  write-on-stderr_ "from-stderr|" false

child-write-tag tag/string:
  write-on-stdout_ "$tag|" false

child-redirect-stderr-to-stdout toit-run/string:
  // Hold a reference to pipe.stdout before creating an extra fd-to-pipe copy
  // below, so closing the temporary copy does not close the original stdout fd.
  pipe.stdout

  // Redirect grandchild's stderr onto our own stdout (fd 1) while inheriting
  // our stdout.  fork3 must not close our stdout or mark it close-on-exec.
  pid := fork3-run_
      pipe.PIPE-INHERITED
      pipe.PIPE-INHERITED
      1
      pipe.PIPE-INHERITED
      pipe.PIPE-INHERITED
      toit-run
      [toit-run, system.program-path, "WRITE-OUT-AND-ERR"]
  expect-equals 0 (pipe.exit-code (wait-for-pid_ pid))

  // Also test passing the standard pipe resource directly (IntResource on
  // POSIX, HandlePipeResource on Windows) as stderr.
  stdout-resource := fd-to-pipe_ pipe-resource-group_ 1
  try:
    pid2 := fork3-run_
        pipe.PIPE-INHERITED
        pipe.PIPE-INHERITED
        stdout-resource
        pipe.PIPE-INHERITED
        pipe.PIPE-INHERITED
        toit-run
        [toit-run, system.program-path, "WRITE-OUT-AND-ERR"]
    expect-equals 0 (pipe.exit-code (wait-for-pid_ pid2))
  finally:
    close-pipe_ stdout-resource pipe-resource-group_

  // Our own stdout must still be open and writable.
  write-on-stdout_ "parent-still-alive|" false

child-write-fd3:
  fd3 := pipe.get-numbered-pipe 3
  fd3.out.write "hello-fd3\n"
  fd3.close

child-low-fds toit-run/string:
  // Ensure the cwd descriptor is open before closing standard streams.
  expect (file.is-directory ".")

  pipe.stdin.close
  pipe.stdout.close

  // Create pipes that reuse low descriptor numbers (0, 1, ...).
  in-pipe := pipe.Stream --parent-to-child
  out-pipe := pipe.Stream --child-to-parent
  pid := fork3-run_
      in-pipe.fd_
      out-pipe.fd_
      pipe.PIPE-INHERITED
      pipe.PIPE-INHERITED
      pipe.PIPE-INHERITED
      toit-run
      [toit-run, system.program-path, "ECHO-STDIN"]
  // fork3 borrows the descriptors, so we close the child ends ourselves.
  file.close_ in-pipe.fd_
  file.close_ out-pipe.fd_

  in-pipe.out.write "low-fd-payload\n"
  in-pipe.close
  result := out-pipe.in.read-all.to-string
  out-pipe.close
  expect-equals 0 (pipe.exit-code (wait-for-pid_ pid))
  expect-equals "low-fd-payload\n" result

// --- Tests ---

/**
Verifies that legacy fork2 (used by existing pkg-host versions) still closes
  the child end of created pipes in the parent, so pipe.fork --create-stdout
  does not deadlock.
*/
test-fork2-backwards-compat toit-run/string:
  process := pipe.fork
      --create-stdout
      toit-run
      [toit-run, system.program-path, "WRITE-TAG", "legacy-fork2"]
  output := process.stdout.in.read-all.to-string
  process.stdout.close
  expect-equals 0 (pipe.exit-code process.wait)
  expect-equals "legacy-fork2|" output

/**
Verifies that invalid descriptor objects throw WRONG_OBJECT_TYPE instead of
  being silently treated as inherited (dead-code bug fix).
*/
test-wrong-object-type toit-run/string:
  args := Array_.ensure [toit-run, system.program-path, "WRITE-TAG", "never"]
  bad-values := [null, "not-an-fd", -2]
  bad-values.do: | bad |
    expect-equals "WRONG_OBJECT_TYPE" (catch: fork3_ process-resource-group_ true bad -1 -1 -1 -1 toit-run args null)
    expect-equals "WRONG_OBJECT_TYPE" (catch: fork3_ process-resource-group_ true -1 bad -1 -1 -1 toit-run args null)
    expect-equals "WRONG_OBJECT_TYPE" (catch: fork3_ process-resource-group_ true -1 -1 bad -1 -1 toit-run args null)
    expect-equals "WRONG_OBJECT_TYPE" (catch: fork2_ process-resource-group_ true bad -1 -1 -1 -1 toit-run args null)
    expect-equals "WRONG_OBJECT_TYPE" (catch: fork2_ process-resource-group_ true -1 bad -1 -1 -1 toit-run args null)
    expect-equals "WRONG_OBJECT_TYPE" (catch: fork2_ process-resource-group_ true -1 -1 bad -1 -1 toit-run args null)

/**
Tests file.Stream borrow semantics on all platforms (including Windows, where
  file handles are non-inheritable by default).
*/
test-file-borrow-semantics toit-run/string tmp-dir/string:
  in-path := "$tmp-dir/in.txt"
  out-path := "$tmp-dir/out.txt"
  file.write-contents --path=in-path "from-child-1|"

  input := file.Stream.for-read in-path
  output := file.Stream.for-write out-path
  try:
    // A failed fork must leave the files open and usable.
    err := catch:
      fork3-run_ input.fd_ output.fd_ pipe.PIPE-INHERITED -1 -1
          "/no-such-program-toit-fork3"
          ["/no-such-program-toit-fork3"]
    expect-not-null err

    // First child reads from input and writes to output.
    pid1 := fork3-run_ input.fd_ output.fd_ pipe.PIPE-INHERITED -1 -1
        toit-run
        [toit-run, system.program-path, "ECHO-STDIN"]
    expect-equals 0 (pipe.exit-code (wait-for-pid_ pid1))

    // Borrow semantics: output is still open in the parent and can be written
    // to directly.
    output.out.write "from-parent|"

    // Borrow semantics: the same file stream can be passed to a second child.
    pid2 := fork3-run_ pipe.PIPE-INHERITED output.fd_ pipe.PIPE-INHERITED -1 -1
        toit-run
        [toit-run, system.program-path, "WRITE-TAG", "from-child-2"]
    expect-equals 0 (pipe.exit-code (wait-for-pid_ pid2))
  finally:
    input.close
    output.close

  expect-equals
      "from-child-1|from-parent|from-child-2|"
      (file.read-contents out-path).to-string

/** Tests passing the same file.Stream for both stdout and stderr. */
test-shared-file-stdout-stderr toit-run/string tmp-dir/string:
  out-path := "$tmp-dir/shared.txt"
  output := file.Stream.for-write out-path
  try:
    pid := fork3-run_ pipe.PIPE-INHERITED output.fd_ output.fd_ -1 -1
        toit-run
        [toit-run, system.program-path, "WRITE-OUT-AND-ERR"]
    expect-equals 0 (pipe.exit-code (wait-for-pid_ pid))
    // Still open in parent after fork3.
    output.out.write "after-shared|"
  finally:
    output.close

  expect-equals
      "from-stdout|from-stderr|after-shared|"
      (file.read-contents out-path).to-string

/** Tests passing the same pipe.Stream for both stdout and stderr. */
test-shared-pipe-stdout-stderr toit-run/string:
  shared := pipe.Stream --child-to-parent
  pid := fork3-run_ pipe.PIPE-INHERITED shared.fd_ shared.fd_ -1 -1
      toit-run
      [toit-run, system.program-path, "WRITE-OUT-AND-ERR"]
  // Borrow semantics: parent owns shared.fd_ and must close it once the child
  // has been started so reading reaches EOF when the child exits.
  file.close_ shared.fd_
  data := shared.in.read-all.to-string
  shared.close
  expect-equals 0 (pipe.exit-code (wait-for-pid_ pid))
  expect-equals "from-stdout|from-stderr|" data

/** Tests redirecting a child's stderr to the parent's stdout (--stderr=pipe.stdout). */
test-stderr-to-stdout toit-run/string:
  process := pipe.fork
      --create-stdout
      --create-stderr
      toit-run
      [toit-run, system.program-path, "REDIRECT-STDERR-TO-STDOUT", toit-run]
  stdout-data := process.stdout.in.read-all.to-string
  stderr-data := process.stderr.in.read-all.to-string
  process.stdout.close
  process.stderr.close
  expect-equals 0 (pipe.exit-code process.wait)
  expect-equals "" stderr-data
  expect-equals
      "from-stdout|from-stderr|from-stdout|from-stderr|parent-still-alive|"
      stdout-data

/** Tests that failed forks do not leak the control pipe fd on POSIX. */
test-posix-failed-fork-no-fd-leak tmp-dir/string:
  count-fds := ::
    stream := directory.DirectoryStream "/dev/fd"
    count := 0
    while stream.next: count++
    stream.close
    count

  // Warm up resource groups.
  expect-not-null (catch: fork3-run_ -1 -1 -1 -1 -1 "/no-such-program" ["/no-such-program"])
  before := count-fds.call
  10.repeat:
    expect-not-null (catch: fork3-run_ -1 -1 -1 -1 -1 "/no-such-program" ["/no-such-program"])
  expect-equals before count-fds.call

/** Tests fd 3 borrow semantics on POSIX. */
test-posix-fd3-borrow toit-run/string tmp-dir/string:
  out-path := "$tmp-dir/fd3.txt"
  output := file.Stream.for-write out-path
  try:
    pid := fork3-run_ -1 -1 -1 output.fd_ -1
        toit-run
        [toit-run, system.program-path, "WRITE-FD3"]
    expect-equals 0 (pipe.exit-code (wait-for-pid_ pid))
    output.out.write "parent-fd3\n"
  finally:
    output.close
  expect-equals "hello-fd3\nparent-fd3\n" (file.read-contents out-path).to-string

/** Tests low-numbered descriptor shuffling on POSIX in an isolated child. */
test-posix-low-fds toit-run/string:
  process := pipe.fork
      toit-run
      [toit-run, system.program-path, "LOW-FDS", toit-run]
  expect-equals 0 (pipe.exit-code process.wait)

// --- Direct primitive helpers ---

process-resource-group_ ::= process-init_
pipe-resource-group_ ::= pipe-init_

fork3-run_ stdin stdout stderr fd-3 fd-4 command/string arguments/List -> any:
  if system.platform == system.PLATFORM-WINDOWS:
    arguments = arguments.map: windows-escape_ it
  return fork3_
      process-resource-group_
      true
      stdin
      stdout
      stderr
      fd-3
      fd-4
      command
      (Array_.ensure arguments)
      null

wait-for-pid_ pid -> int:
  wait-for_ pid
  state := monitor.ResourceState_ process-resource-group_ pid
  try:
    return state.wait
  finally:
    state.dispose

windows-escape_ arg/string -> string:
  if (arg.index-of " ") < 0 and (arg.index-of "\t") < 0 and (arg.index-of "\"") < 0:
    return arg
  return "\"$(arg.replace --all "\"" "\\\"")\""

process-init_:
  #primitive.subprocess.init

wait-for_ subprocess -> none:
  #primitive.subprocess.wait-for

pipe-init_:
  #primitive.pipe.init

fd-to-pipe_ group fd:
  #primitive.pipe.fd-to-pipe

close-pipe_ resource group:
  #primitive.pipe.close

fork2_ group use-path stdin stdout stderr fd-3 fd-4 command arguments environment:
  #primitive.pipe.fork2

fork3_ group use-path stdin stdout stderr fd-3 fd-4 command arguments environment:
  #primitive.pipe.fork3

write-on-stdout_ message/string add-newline/bool -> none:
  #primitive.core.write-on-stdout

write-on-stderr_ message/string add-newline/bool -> none:
  #primitive.core.write-on-stderr
