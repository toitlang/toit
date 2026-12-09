// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import system.containers

// A process that spins in any one loop form is preempted and killed when it
// exceeds its run-time limit. Each form below repeats only through itself
// (nested three deep, 125 million iterations of the innermost block; seconds
// on a host): the loop steps LOOP_REPEAT and LOOP_ARRAY do not check for
// preemption, the block call each one branches back to does (the verifier
// rule `loop_calls`), and `while` and `for` check at their backward branch.
// A form without a checked point per iteration would run to its end and
// exit with EXIT-NOT-PREEMPTED instead of EXIT-CPU-BUDGET. See
// loop-forms-test (the forms are accepted and compute their results) and
// quota-run-time-repeat-test, quota-run-time-do-test.

N ::= 500

spin-call x/int -> int: return x + 1

SPINS ::= [
  // repeat with the implicit parameter.
  :: N.repeat: N.repeat: N.repeat: it,
  // repeat whose block calls a method.
  :: N.repeat: N.repeat: N.repeat: spin-call it,
  // repeat with an explicit parameter.
  :: N.repeat: | i | N.repeat: | j | N.repeat: | k | i + j + k,
  // repeat with a block in a variable.
  ::
    b := : null
    N.repeat: N.repeat: N.repeat b,
  // repeat with an empty block.
  :: N.repeat: N.repeat: N.repeat: null,
  // repeat with continue.repeat.
  :: N.repeat: N.repeat: N.repeat: continue.repeat it,
  // Array_.do (LOOP_ARRAY).
  ::
    a := Array_ N 0
    a.do: a.do: a.do: it,
  // List.do on a list literal's growable backing.
  ::
    l := []
    N.repeat: l.add it
    l.do: l.do: l.do: it,
  // List.do of a fixed-size list.
  ::
    l := List N 0
    l.do: l.do: l.do: it,
  // List.do --reversed.
  ::
    l := List N 0
    l.do --reversed: l.do --reversed: l.do --reversed: it,
  // ByteArray.do.
  ::
    b := ByteArray N
    b.do: b.do: b.do: it,
  // string.do.
  ::
    s := "x" * N
    s.do: s.do: s.do: it,
  // Map.do.
  ::
    m := {:}
    N.repeat: m[it] = it
    m.do: m.do: m.do: | k v | k + v,
  // Set.do.
  ::
    s := {}
    N.repeat: s.add it
    s.do: s.do: s.do: it,
  // for.
  ::
    for i := 0; i < N; i++:
      for j := 0; j < N; j++:
        for k := 0; k < N; k++: null,
  // while.
  ::
    i := 0
    while i < N * N * N: i++,
]

// The exit code of a spin that ran to its end.
EXIT-NOT-PREEMPTED ::= 3

// One untrusted container per form, one after the other (sandbox-test's
// sibling is left out: a sibling started right after the previous one
// stopped can still meet that one's service registration).
main args:
  if args is Map:
    SPINS[args["form"]].call
    print "form $args["form"]: not preempted"
    exit EXIT-NOT-PREEMPTED
  SPINS.size.repeat: | form/int |
    sandboxed := containers.start containers.current {"form": form}
        --untrusted
        --quotas={"run-time-ms": 20}
    code := sandboxed.wait
    print "form $form: exit $code"
    expect-equals containers.EXIT-CPU-BUDGET code
  print "OK"
