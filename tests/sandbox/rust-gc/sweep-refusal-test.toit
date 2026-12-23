// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

/**
Tests that the sweeping full collection (CMake TOIT_SANDBOX_RUST_GC_SWEEP,
  TOIT_SANDBOX_GC=rust-sweep) refuses a sandbox nothing that the compacting
  collection gives it, on each refusal path: an object allocation, an
  external allocation, a stack growth and a received message (a service
  reply). The reason (verified/gc/SWEEP.md section 6, the policy): every
  refusal comes after the retry loop's try-hard collection, and a try-hard
  collection compacts.

Each scenario: an untrusted container with a 3 MB heap quota first leaves
  half-dead pages behind (so a sweep leaves fillers), then grows on one path
  step by step (for the stack path it first fills its heap to the quota and
  frees 8 KB, so that only the stack grows). With the compacting collector (TOIT_SANDBOX_GC=rust-inplace)
  the test finds the step at which the path is refused, M; then it runs the
  sweep mode, with the waste trigger and the minimum heap size off (so only
  the try-hard and bound rules compact), to 90 % of M, which must succeed,
  and to 2 M, which must be refused right after a try-hard compaction (the
  trace shows one) at step M up to the pages' tails: within 1 % of M
  (SWEEP.md 6.1: the step may differ by page-tail packing, since the sweeps
  change the order the compaction packs the live objects in; the same step
  on 64-bit hosts, one step earlier on the 32-bit host build with 32 KB
  pages for the object path, 2156 against 2157). Verify mode on.
*/

import expect show *
import ..sandbox-util show *

PROGRAM ::= """
import system.containers
import system.services show ServiceSelector ServiceProvider ServiceHandler ServiceClient

interface ReplyService:
  static SELECTOR ::= ServiceSelector
      --uuid="6a0c1d52-93b4-4e1f-8d3a-2f7c5b9e0a41"
      --major=1
      --minor=0
  reply n/int -> List
  static REPLY-INDEX ::= 0

class ReplyClient extends ServiceClient implements ReplyService:
  static SELECTOR ::= ReplyService.SELECTOR
  constructor selector/ServiceSelector=SELECTOR:
    super selector
  reply n/int -> List:
    return invoke_ ReplyService.REPLY-INDEX n

class ReplyProvider extends ServiceProvider implements ServiceHandler:
  constructor:
    super "test/sweep-refusal" --major=1 --minor=0
    provides ReplyService.SELECTOR --handler=this
  accepts-untrusted-clients -> bool:
    return true
  handle index/int arguments/any --gid/int --client/int -> any:
    // About 2 KB of strings in the client's heap.
    return List 20: "reply \$arguments \$it " * 6

recurse depth/int -> int:
  if depth == 0: return 0
  return 1 + (recurse depth - 1)

main args:
  if args is Map:
    grow args["path"] args["steps"]
    return
  provider := ReplyProvider
  provider.install
  container := containers.start containers.current {"path": args[0], "steps": int.parse args[1]}
      --untrusted
      --quotas={"heap": 3_000_000}
      --services=[ReplyService.SELECTOR]
  container.wait
  provider.uninstall

grow path/string steps/int -> none:
  // Half-dead pages: every other fragment dies.
  fragments := []
  20_000.repeat: fragments.add (ByteArray 64)
  half := []
  fragments.size.repeat: if it % 2 == 0: half.add fragments[it]
  fragments = []
  client := path == "receive" ? ReplyClient : null
  if client: client.open
  live := []
  done := 0
  if path == "stack":
    // Fill the heap to its quota, then free a little: what follows grows
    // only the stack.
    catch: while true: live.add (ByteArray 1_000)
    8.repeat: live.remove-last
  exception := catch:
    steps.repeat: | step |
      if path == "object": live.add (ByteArray 1_000)
      if path == "external": live.add (ByteArray 40_000)
      if path == "stack":
        if (recurse 10 * (step + 1)) < 0: throw "unreachable"
      if path == "receive": live.add (client.reply step)
      done = step + 1
  live = []  // Printing allocates.
  half = []
  print "path \$path \$(exception ? "refused" : "fits") \$done \$exception"
"""

PATHS ::= ["object", "external", "stack", "receive"]

main args:
  toit-run := args[0]
  with-tmp-directory: | dir |
    source := "$dir/sweep-refusal-main.toit"
    write-file source PROGRAM
    paths := args.size > 1 ? args[1..] : PATHS
    paths.do: | path/string |
      m := steps-reached toit-run source path 1_000_000 {"TOIT_SANDBOX_GC": "rust-inplace"} --refused
      fits := m * 9 / 10
      sweep-env := {
        "TOIT_SANDBOX_GC": "rust-sweep",
        "TOIT_SANDBOX_GC_SWEEP_MIN_KB": "0",
        "TOIT_SANDBOX_GC_SWEEP_WASTE_DIV": "0",
        "TOIT_SANDBOX_GC_SWEEP_TRACE": "1",
      }
      steps-reached toit-run source path fits sweep-env --no-refused
      big := steps-reached toit-run source path 2 * m sweep-env --refused --hard
      // Refused at the compacting collector's step up to the pages' tails:
      // the state after the try-hard compaction holds the same live objects,
      // packed in another order.
      expect (big - m).abs * 100 <= m
      print "$path: compacting refused at $m; sweeping fits $fits, refused at $big"
  print "sweep-refusal-test OK"

/// Runs the program on [path] for [steps] steps; returns the steps done.
/// Expects the run refused (an exception, or the container stopped for
/// want of memory) when [refused], else all steps done.
steps-reached toit-run/string source/string path/string steps/int env/Map --refused/bool --hard/bool=false -> int:
  environment := {"TOIT_BYTECODE_FORMAT": "2", "TOIT_V2_UNCHECKED": "0", "TOIT_SANDBOX_GC_VERIFY": "1"}
  env.do: | key value | environment[key] = value
  result := run-process [toit-run, source, path, "$steps"] --timeout-ms=300_000 --environment=environment
  lines := (result.output.split "\n").filter: it.starts-with "path $path "
  if result.exit-code != 0 or lines.size != 1: print result.output
  else: print lines[0]
  expect-equals 0 result.exit-code
  expect-equals 1 lines.size
  parts := lines[0].split " "
  done := int.parse parts[3]
  if refused:
    expect-equals "refused" parts[2]
  else:
    expect-equals "fits" parts[2]
    expect-equals steps done
  if (env.get "TOIT_SANDBOX_GC") == "rust-sweep":
    // Sweeps happened in the sandbox (the parent keeps the generational
    // collector with rust-sweep).
    expect (result.output.contains "[rust-sweep] sweep ")
  if hard:
    // The refusal came after a try-hard collection, which compacts.
    expect (result.output.contains "[rust-sweep] compact reason=hard")
  return done
