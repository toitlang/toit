<!-- Copyright (C) 2026 Toit contributors. -->
# Red-team round 6

Regression round for a finding of branch proofs/resource-bounds
(docs/sandbox-guarantee.md, section 7, item 12): the loop steps
LOOP_REPEAT and LOOP_ARRAY (format note 19) do not check for preemption,
and the verifier accepted a loop step whose body does not call. Such a loop
(the counter reset on every iteration, or a limit of `2^30` with a body of
one POP) never returned to the scheduler, and the run-time limit's kill
never took effect. Since branch fix/loop-preemption the verifier requires
that a loop step's target is an INVOKE_BLOCK (`verifier::loop_calls`); the
block call pushes a frame, where the core checks for preemption, or raises,
which unwinds the loop's frame (`verified/core/src/cpu.rs`,
`theorem_loop_calls`).

See `ATTEMPTS.txt` for the cases. Every loop without its block call at the
target is rejected; the compiled shape and the same shape assembled by hand
run, with the same output on the normal and the ASan/UBSan build.

## Battery (wired into `verified/check.sh --tests`, section `redteam6-L`)

Takes `HOSTRUN` (normal build), `ASANRUN` (build/asan) and `WORK` from the
environment and self-checks (exit 1 on an unexpected verdict, a crash, a
sanitizer report or a hang).

| Battery | Line | What it does |
|---|---|---|
| `battery-L.sh` | L | replaces the body of `victim` (repro/loops.toit, compiled untrusted) with assembled code (tools/asm.toit; a loop step's operand is the number `back \| slot << 16`): the compiled shape and a hand-made loop whose target is the block call (accepted, prints the block's three calls), and loops whose target is not an INVOKE_BLOCK: the counter reset (LOOP_REPEAT and LOOP_ARRAY), the largest 32-bit smi as the limit with a body of one POP, a static call instead of the block call, a forward branch around the block call, and the step branching to itself (rejected) |

The compiled loops stay preemptible: tests/sandbox/quota-run-time-repeat-test
and quota-run-time-do-test (nested `repeat` and `Array.do`, killed at a
20 ms run-time limit).

## Notes

* No trusted run: a trusted program is not verified, and the rejected loops
  spin by design.
* `repro/L-results.txt` is a recorded run (the verdicts; the battery does not
  compare against it).
