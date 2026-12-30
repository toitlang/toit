// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

// Helpers for the sandbox / interpreter-hardening tests: compiling programs
// to snapshots, running them, and patching the bytecodes of a snapshot.

import crypto.sha256
import encoding.base64
import host.directory
import host.file
import host.pipe
import system

with-tmp-directory [block]:
  tmp-dir := directory.mkdtemp "/tmp/toit-sandbox-test-"
  try:
    block.call tmp-dir
  finally:
    directory.rmdir --recursive --force tmp-dir

/** The result of running a process: its merged output and raw exit value. */
class RunResult:
  output/string
  exit-value/int
  constructor .output .exit-value:

  exit-code -> int?: return pipe.exit-code exit-value
  exit-signal -> int?: return pipe.exit-signal exit-value

  /**
  The lines of the output, each without the "[sandbox <gid>] " prefix the
    system process puts before every line a sandbox prints.
  */
  lines -> List:
    return (output.split "\n").map: without-sandbox-prefix it

/**
Returns $output followed by the trace messages in it, each decoded from
  base64 and as text: the system prints a sandbox's stack trace as a device
  does, on a "jag decode <base64>" line (trace-using-print in
  system/containers.toit), never decoded. The exception's text is in the
  trace message as the program wrote it.
*/
with-traces output/string -> string:
  result := output
  (output.split "\n").do: | line/string |
    index := line.index-of "jag decode "
    if index >= 0:
      result += "\n" + (base64.decode line[index + "jag decode ".size..]).to-string-non-throwing
  return result

/**
The $line without the "[sandbox <gid>] " prefix the system process puts
  before every line a sandbox prints, if it has one.
*/
without-sandbox-prefix line/string -> string:
  if not line.starts-with "[sandbox ": return line
  end := line.index-of "] "
  if end < 0: return line
  return line[end + 2..]

/**
Runs $args, capturing merged stdout+stderr. If $timeout-ms is given and the
  process does not exit in time, it is killed (and the result signal is set).
*/
run-process args/List --timeout-ms/int?=null --environment/Map?=null -> RunResult:
  process := pipe.fork
      --use-path
      --create-stdout
      --create-stderr
      --environment=environment
      args[0]
      args
  stdout-bytes/ByteArray? := null
  stderr-bytes/ByteArray? := null
  exit-value/int := 0
  timed-out := false
  Task.group [
    :: stdout-bytes = process.stdout.in.read-all,
    :: stderr-bytes = process.stderr.in.read-all,
    ::
      if timeout-ms:
        exception := catch: with-timeout --ms=timeout-ms: exit-value = process.wait
        if exception:
          timed-out = true
          process.kill --wait --hard-after-ms=500
          exit-value = process.wait
      else:
        exit-value = process.wait,
  ]
  output := ""
  if stdout-bytes: output += stdout-bytes.to-string-non-throwing
  if stderr-bytes: output += stderr-bytes.to-string-non-throwing
  return RunResult output exit-value

/**
Compiles $source to a snapshot at $out using the compiler at $compiler.

If $untrusted, compiles for an untrusted container (toit.compile
  --untrusted: format 2, no trusted-only opcodes, a shipped certificate).
*/
compile-snapshot compiler/string source/string out/string --untrusted/bool=false -> none:
  flags := untrusted ? ["--untrusted"] : []
  result := run-process [compiler] + flags + ["-w", out, source]
  if result.exit-code != 0:
    throw "compilation failed: $result.output"

/**
The "verifier:" lines (TOIT_VERIFY_TIME=1: one per verification) of $output
  that the $baseline output of a run of the same program in the same
  configuration, which starts no untrusted program, does not have.

A VM may verify the trusted programs it runs, whatever they do: debug builds
  do (V2MethodTable::verify_trusted_by_default), release builds do not, so
  a test that asks whether an untrusted program was verified compares with
  the baseline instead of looking for any "verifier:" line. Lines are
  compared up to their first ';' (the result and the program's size; the
  timings that follow differ between runs), each baseline line taking away
  one equal line.
*/
new-verifier-lines output/string baseline/string -> List:
  key := : | line/string | (line.split ";")[0]
  lines := : | text/string | (text.split "\n").filter: it.starts-with "verifier: "
  counts := {:}
  (lines.call baseline).do: | line/string |
    k := key.call line
    counts[k] = (counts.get k --if-absent=: 0) + 1
  return (lines.call output).filter: | line/string |
    k := key.call line
    n := counts.get k --if-absent=: 0
    if n > 0: counts[k] = n - 1
    n == 0

/**
The output of the installer install-verdict-installer.toit run by $run with
  $environment, its flash registry the new file $registry, asked to start an
  image that is not installed: a baseline for $new-verifier-lines that
  starts no untrusted program. Checks that the VM ran the installer.
*/
baseline-output run/string installer/string environment/Map registry/string -> string:
  env := environment.copy
  env["TOIT_FLASH_REGISTRY_FILE"] = registry
  result := run-process ["setarch", "-R", run, installer, "start", "00000000-0000-0000-0000-000000000000"]
      --environment=env
      --timeout-ms=60_000
  if not result.output.contains "listed: false": throw "baseline run failed: $result.output"
  return result.output

/** Writes $content to a new file $path. */
write-file path/string content/string -> none:
  file.write-contents content --path=path

/**
Finds the offset of the bytecodes inside the snapshot $snapshot-bytes, given
  the raw $bytecodes (as emitted by `toit.run --verify --emit-bytecodes`).
Returns -1 if not found.
*/
find-bytecodes snapshot-bytes/ByteArray bytecodes/ByteArray -> int:
  if bytecodes.size == 0 or bytecodes.size > snapshot-bytes.size: return -1
  first := bytecodes[0]
  last-start := snapshot-bytes.size - bytecodes.size
  i := 0
  while i <= last-start:
    start := snapshot-bytes.index-of first --from=i --to=(last-start + 1)
    if start < 0: return -1
    matches := true
    for j := 1; j < bytecodes.size; j++:
      if snapshot-bytes[start + j] != bytecodes[j]:
        matches = false
        break
    if matches: return start
    i = start + 1
  return -1

/**
The offset of the image id in an image file of this word size (see
  `content-id-offset` in tools/snapshot_to_image.toit).
*/
IMAGE-ID-OFFSET ::= system.BYTES-PER-WORD + 8

/**
Returns a copy of the image file $bytes (built for this word size) whose id
  is its content id: the first 16 bytes of the SHA-256 of the bytes with
  the id zeroed (see `content-id` in tools/snapshot_to_image.toit). The
  system installs an untrusted image only with that id; a test that puts
  an image together from parts gives it its content id with this.
*/
with-content-id bytes/ByteArray -> ByteArray:
  result := bytes.copy
  result.replace IMAGE-ID-OFFSET (ByteArray 16)
  sha := sha256.Sha256
  sha.add result
  result.replace IMAGE-ID-OFFSET sha.get[..16]
  return result
