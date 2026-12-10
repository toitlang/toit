// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

/**
Tests that the evacuating full collection (CMake TOIT_SANDBOX_RUST_GC_EVACUATE,
  TOIT_SANDBOX_GC=rust-evacuate) refuses a sandbox nothing that the
  compacting collection gives it, on each refusal path: an object
  allocation, an external allocation, a stack growth and a received message
  (a service reply). The reasons (verified/gc/EVACUATE.md section 9, the
  policy): the target pages an evacuation adds are admitted against the
  heap quota as any page is, and every refusal comes after the retry loop's
  try-hard collection, which compacts. (sweep-refusal-test.toit is the same
  test for the sweep mode.)

Each scenario: an untrusted container with a 3 MB heap quota first leaves
  half-dead pages behind (so a sweep leaves fillers), then grows on one path
  step by step (for the stack path it first fills its heap to the quota and
  frees 8 KB, so that only the stack grows). With the compacting collector (TOIT_SANDBOX_GC=rust-inplace)
  the test finds the step at which the path is refused, M; then it runs the
  evacuate mode, with the waste compaction and the minimum heap size off (so
  the waste trigger evacuates and only the try-hard and bound rules
  compact), to 90 % of M, which must succeed, and to 2 M, which must be
  refused at step M too. Verify mode on.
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
    super "test/evacuate-refusal" --major=1 --minor=0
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

// The evacuations of the last run that moved objects into added target
// pages, and whether it compacted trying hard.
moving_ := 0
hard_ := false

main args:
  toit-run := args[0]
  with-tmp-directory: | dir |
    source := "$dir/evacuate-refusal-main.toit"
    write-file source PROGRAM
    paths := args.size > 1 ? args[1..] : PATHS
    paths.do: | path/string |
      // A collection every 8 pages (TOIT_SANDBOX_GC_BUDGET), so that some
      // happen below the quota, where an evacuation can add target pages.
      base := {
        "TOIT_SANDBOX_GC_BUDGET": "8",
        "TOIT_SANDBOX_GC_SWEEP_TRACE": "1",
      }
      compact-env := base.copy
      compact-env["TOIT_SANDBOX_GC"] = "rust-inplace"
      m := steps-reached toit-run source path 1_000_000 compact-env --refused
      fits := m * 9 / 10
      evac-env := base.copy
      evac-env["TOIT_SANDBOX_GC"] = "rust-evacuate"
      evac-env["TOIT_SANDBOX_GC_SWEEP_MIN_KB"] = "0"
      evac-env["TOIT_SANDBOX_GC_SWEEP_WASTE_DIV"] = "0"
      // 1. Target pages added at every collection the policy leaves to the
      // waste rule, but nothing evacuated (no page qualifies): the verify
      // mode checks that they were admitted against the quota; the refusal
      // comes after a try-hard compaction, near the compacting collector's
      // step (not exactly at it: the compaction packs the live objects in
      // their address order, and an unused target page kept as the spare
      // page puts later objects at its address; EVACUATE.md section 9).
      admit-env := evac-env.copy
      admit-env["TOIT_SANDBOX_GC_SWEEP_FORCE"] = "evacuate"
      admit-env["TOIT_SANDBOX_GC_EVAC_MAXOCC"] = "0"
      admitted := steps-reached toit-run source path 2 * m admit-env --refused
      expect (admitted - m).abs * 100 <= m
      expect hard_
      // 2. The policy: fits at 90 %, and is refused, right after a try-hard
      // compaction, near the compacting collector's step. Not exactly at it
      // when objects moved: the compaction packs the live objects in their
      // address order, which the evacuations changed, so the pages' tails
      // differ (EVACUATE.md section 9, the policy).
      steps-reached toit-run source path fits evac-env --no-refused
      moved-fits := moving_
      big := steps-reached toit-run source path 2 * m evac-env --refused
      expect hard_
      expect (big - m).abs * 100 <= m
      print "$path: compacting refused at $m; target pages only refused at $admitted; evacuating fits $fits ($moved-fits moving evacuations), refused at $big ($moving_ moving evacuations)"
  print "evacuate-refusal-test OK"

/// Runs the program on [path] for [steps] steps; returns the steps done.
/// Expects the run refused (an exception, or the container stopped for
/// want of memory) when [refused], else all steps done. Sets [moving_] and
/// [hard_] from the trace.
steps-reached toit-run/string source/string path/string steps/int env/Map --refused/bool -> int:
  environment := {"TOIT_BYTECODE_FORMAT": "2", "TOIT_V2_UNCHECKED": "0", "TOIT_SANDBOX_GC_VERIFY": "1"}
  env.do: | key value | environment[key] = value
  result := run-process [toit-run, source, path, "$steps"] --timeout-ms=300_000 --environment=environment
  output-lines := result.output.split "\n"
  lines := output-lines.filter: it.starts-with "path $path "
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
  moving_ = (output-lines.filter: | line/string |
    line.starts-with "[rust-sweep] evacuate " and not line.contains "moved_kb=0 " and not line.ends-with "targets=0").size
  hard_ = output-lines.any: it.starts-with "[rust-sweep] compact reason=hard "
  return done
