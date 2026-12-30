<!--
Copyright (C) 2026 Toit contributors.

This library is free software; you can redistribute it and/or
modify it under the terms of the GNU Lesser General Public
License as published by the Free Software Foundation; version
2.1 only.

This library is distributed in the hope that it will be useful,
but WITHOUT ANY WARRANTY; without even the implied warranty of
MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the GNU
Lesser General Public License for more details.

The license can be found in the file `LICENSE` in the top level
directory of this repository.
-->

# What the sandbox guarantees

This document states what is machine-checked about running an untrusted
Toit program on the verified interpreter, what that statement rests on,
what it does not cover, and the work that would remove its
qualifications. It is written for a reader who knows how claims like
those of seL4 or CompCert are worded, and it tries to be read the same
way: a theorem, its hypotheses, and its trusted computing base (TCB).

Every number is computed from the repository at commit `cab636881`
(2026-11-26) plus the commit that adds this document and
`verified/core/src/process.rs`. Branch prims/trust-round (2026-11-26)
updated the numbers and statements of roadmap items 4, 5 and 6 (sections
1.2, 1.3, 1.5, 2.4, 2.7, 5, 6, 7). Branch loader/proved (2026-11-28,
format note 24) updated sections 1.1, 1.2, 2.3, 2.4, 2.6 and roadmap
items 8 and 9: the program image is read in place by one proven reader
shared by the verifier and the core, and the loader's contract is
derived instead of assumed. Branch proofs/read-only-theorem
(2026-11-29) added clause 7 (section 1.1), its statement (1.2), and
updated 1.3, 2.4, roadmap items 4 and 4a and section 6. Branch
proofs/prims-read-only (2026-11-29) updated clause 7, sections 1.3 and 2.4,
roadmap item 4a and section 6: the read-only clause proved per C++
primitive for the objects. Branch proofs/ro-bytes (2026-11-30) updated
clause 7, sections 1.3 and 2.4, roadmap item 4a and section 6: the bytes
of read-only strings and byte arrays too. Branch proofs/never-oom (2026-11-30)
updated section 2.4 and roadmap item 6: the retry rule's class (a), the
primitives that cannot fail for want of memory, proved instead of checked
by the text of their bodies. Branch proofs/resource-bounds (2026-11-30)
added clauses 8 (CPU: work between repeat points) and 9 (bounded
mailbox), their statements (1.2), and updated 1.3, 3, roadmap item 14 and
section 7 (items 12 and 13: an accepted program can loop on LOOP_REPEAT
without reading the preemption flag; an unchecked counter increment).
Branch fix/loop-preemption (2026-11-30) closed item 12 (a verifier rule,
new epoch) and updated clause 8, its statements (1.2), 1.3, 3 and roadmap
item 14a. Branch proofs/cpu-gaps (2026-11-30) updated clause 8, its
statements (1.2) and roadmap items 14b and 14c: the UNWIND amortization
proved, the task transfer's step proved (and the claim of at most one
transfer between calls corrected), and the core's reads of the
preemption word made ghost events with verified contracts at every read
site (new epoch, view.rs). Branch proofs/cpu-run-level (2026-11-30)
updated clause 8, its statements (1.2) and roadmap item 14c: the
run-level statement proved as `run_loop`'s invariant
(`theorem_run_bounded`, `theorem_run_preempted`; ghost only, no epoch
change), task transfers its named exception. Branch proofs/cpu-transfers
(2026-12-01) updated clause 8, its statements (1.2), 1.3 and roadmap item
14c: the task transfers are no longer an exception (a measure of all
tasks, `cpu_tasks::gpsi`, with `theorem_cpu_step_tasks`,
`theorem_run_bounded_tasks`, `theorem_run_preempted_tasks`; ghost only,
no epoch change). Branch proofs/cpu-read-coverage (2026-12-03) updated
clause 8, its statements (1.2) and roadmap item 14c: that every checked
point of a run reads the preemption word is a stated theorem about
`run_loop` (`theorem_checked_ops`, `theorem_run_checked_reads`; ghost
only, no epoch change), no longer by inspection of the handlers.
Branch proofs/cpu-clear-discipline (2026-12-03) updated clause 8, its
statements (1.2: H-store narrowed to the C++) and roadmap item 14c: the
core's clear of the preemption word proved to come only after the run's
last read, on its way out with `RESULT_PREEMPTED`
(`theorem_clear_discipline`; ghost only, new epoch b66373fe for view.rs).
Branch fix/receive-quota
(2026-12-01) fixed section 7 items 14 (a received message is charged to
the heap quota) and 15 (the first limit, slack one page) and updated
clause 10, its statements (1.2, heap jobs: H-RECV gone) and roadmap item
14c; it also merged roadmap row 14, which
appeared twice. Branch proofs/heap-bound (2026-12-03) updated clause 10
(the heap bound, a Verus theorem over whole runs), its statements (1.2:
`theorem_process_heap_bound`, the heap jobs with the TOIT_SANDBOX_RUST_GC
family, H-GC narrowed), roadmap row 14 (c) (new epoch 4347fb1f (c5ae707e before the merge of wip/collector-proofs)) and section 7 (item 16: the copying mode's size guard wrapped; fixed).
Branch proofs/h-gc-default (2026-12-09) narrowed H-GC, the default
collector's contract, to its memory safety (1.2, heap jobs: the access
check `counter-access` and the collection jobs `heap-quota-gc-*`; clause
10; roadmap row 14 (c)); no code or epoch change.
Branch fix/loop-forms (2026-12-09) added to section 7, item 12 the table
of the loop forms the compiler emits and why each meets the verifier rule
`loop_calls` (all do, at -O1 and -O2; `10.repeat: sum += it` is accepted
and preemptible), with references from clause 8 and 1.2; tests only, no
compiler, verifier, core or epoch change.
Branch proofs/review-mainline (2026-12-09) extended the access check
`counter-access` to the proved collector's configuration (1.2, heap
jobs: H-GC and H-GC-R; clause 10; roadmap row 14 (c)); no code or epoch
change.
Branch integrate/collectors (2026-12-19) put the proved collector's
minor, sweeping and evacuating texts into force by independent review
(section 2.8, the new inventory of what they assume and what is
UNPROVED; clause 10 and 1.2, heap jobs: H-GC-R's evacuation variant, the
floor's fourth site and two inventory rows; 2.3 to 2.5; section 6), for
host builds with their CMake options only. With it the main line takes the
collector line's stage D (the remembered-set invariant in the core's
heap view, `view.rs`, ghost only, and `Heap::set_word`'s contract): new
verification epoch 1a26eb71 (e9d0cdb2 before). The default device code
is otherwise unchanged (the epoch word only), but after a firmware update
from an earlier build every installed untrusted container had to be
reinstalled. (Since d5a355134, 2026-12-26, a firmware keeps the
certificate of an untrusted image it installs, and a later firmware with
another epoch verifies the image again with it at its first start instead;
since 2026-12-29 it records that verdict in the certificate block's
verdict log when the image has one with a free slot, and otherwise (or
when that write fails) verifies the image again at the first start of
every boot, verified/spec/format/18-shipped-certificate.md, step 5.)
The commit of 2026-12-26 (ce4e03ced, "Proved GC redesign", on the line
of 4ba75b7be) replaced the minor and the sweeping collections, removed the
evacuating one, aging, split promotion, the tails and bound-rule knobs,
eight model-checker harnesses and seven mutant scripts, and left this
document unchanged. The texts that integrate/collectors put into force for
the removed code are no longer in force; section 2.8 now states, for the
code of that commit, what is proved, assumed, tested and UNPROVED, with
the defects found (D1 to D5) and the proof plans (branch
texts/collector-truth).
Where a number comes from a document
rather than from code, the document is named.

Contents:

1. [The claim](#1-the-claim)
2. [What the claim rests on](#2-what-the-claim-rests-on)
3. [What the claim does not cover](#3-what-the-claim-does-not-cover)
4. [Public wording at three strengths](#4-public-wording-at-three-strengths)
5. [Roadmap](#5-roadmap)
6. [Decisions for the owner](#6-decisions-for-the-owner)
7. [Discrepancies found while writing this](#7-discrepancies-found-while-writing-this)

## 1. The claim

### 1.1 The theorem in words

Let *P* be a program in bytecode format 2, installed or launched as an
untrusted container, so that the format-2 verifier ran on it under the
untrusted rules and accepted it with its certificate (on a device at
install time, with the verdict recorded under the current verification
epoch, or, after a firmware update that changed the epoch, at the
program's first start with the certificate kept from its install, with
that verdict recorded under the new epoch in the certificate block's
verdict log, or kept in RAM for the boot when the image has no log, its
log is full or the record cannot be written, and kept nowhere when the
registry's flash was written during that verification; at launch on a
host). The SDK's switch for such programs is
`toit compile --untrusted`: it emits checked code only, at any
optimization level (`toit run --untrusted` likewise), and writes the
snapshot with its certificate only if the verifier of the same build
accepts it (docs/format2-migration.md, "Trusted and untrusted
compilation"). The theorem does not depend on how P was compiled, nor on
the optimization level, which the verifier does not see: P and its
certificate are attacker input (section 1.4), admitted by the device's
verifier alone. The compiler is trusted only through the trusted
containers and the system program it compiles, which are in the TCB
(section 2.3, "Trusted programs"). Let the VM be built with the verified core
(`TOIT_VERIFIED_CORE`). Then, under the contracts listed after the
clauses (and in section 2), for every run of the process, at either word
size (32 or 64 bits):

1. **Refinement.** At the start of every run (and, inside the run loop,
   after every instruction: the loop invariant, not an exported theorem) the interpreter's memory represents a state
   *s* of the formal format-2 semantics (`verified/spec/src/v2/spec.rs`)
   that the semantics reaches from *P*'s initial state by its own
   transitions and garbage collections.
2. **No undefined step.** *s* is well formed (`wf`), and the step from *s*
   is not stuck, nor is any completion of a primitive call or of a raised
   exception. "Stuck" is the spec's name for every situation a defensive
   interpreter would have to check at run time: an instruction outside
   the code or truncated, a stack slot outside the frame, a value of the
   wrong kind (not a small integer, object, instance, array, block),
   a field index out of range, a table index out of range, a call or
   branch target that is not a method or not in the code, a write to the
   read-only program heap, an arity mismatch, a malformed unwinding
   token, an allocation of a non-instance class, a fatal error
   (`Stuck` in `verified/spec/src/types.rs`). The defined failures
   (exceptions, out of memory, stack overflow, exit, uncaught exception,
   task end) are ordinary outcomes.
3. **The interpreter's own memory safety.** Every memory access the
   verified core makes while running *P* is in bounds of memory it holds
   a permission for, and the core has no undefined behaviour (Verus
   checks every function in `verus!` blocks for overflow, bounds and its
   contract; raw memory is read and written only through `vstd::raw_ptr`
   permissions).
4. **The machine's own objects.** The task objects' stack fields and ids,
   which the machine interprets and the program cannot read or write,
   keep the meaning the machine gives them (`machine_objects_ok`).
5. **No deep sleep, no reset.** An untrusted program cannot halt the
   device into deep sleep or reset it through bytecode (`accepts` with
   `trusted == false` rejects HALT 2 and 3).
6. **Only the primitives of its policy.** Every PRIMITIVE step of *P* names
   a primitive that the primitive table of its policy (the table the
   verdict was computed with, `PrimitivePolicy::verifier_arities`) allows
   with the frame's arity, denies or does not have; the core runs a
   primitive, its C++ entry or its Rust port, only if the table allows it,
   and completes a denied one with PERMISSION_DENIED and an absent one
   with PRIMITIVE_LOOKUP_FAILED without calling anything (since
   2026-11-26, branch verifier/single-pass).
7. **Read-only program data, over whole runs.** In every state of every
   run (any number of steps, task switches, primitive calls, retries and
   collections), every object of *P*'s program heap (the objects the
   image check decoded) has the id, class, read-only flag and contents it
   was loaded with, lies in the program-heap address range, and holds
   only small integers and references to program-heap objects, which are
   read-only (since 2026-11-29, branch proofs/read-only-theorem;
   `theorem_process_program_heap`). For the C++ primitives this rests on
   the read-only clause of their contract (section 2.4, "Read-only
   objects"): proved per primitive, for the objects since 2026-11-29
   (branch proofs/prims-read-only: header, class, length, fields,
   elements, auxiliary words; VeriFast `ro_kept` for 97 C++ bodies, ESBMC
   jobs for 11, the other 42 never run for untrusted code) and for the
   bytes of read-only strings and byte arrays since 2026-11-30 (branch
   proofs/ro-bytes: VeriFast's heap predicate holds their bodies at half,
   so none of the 97 can write them; the 11 jobs compare them), and still
   assumed for the seam that relates a C++ primitive's contract to the
   spec's completion (`gc_call_primitive`, as for every clause of the
   contract) and of the allocators that the primitives call (contract
   only, TRUSTED.md V2) that they write no program-heap byte.
8. **CPU: work between repeat points** (since 2026-11-30, branch
   proofs/resource-bounds; `theorem_cpu_step`, `theorem_cpu_quiet`).
   Every step of a run (the run relation `advances` of `run_loop`'s
   invariant) is a *repeat point* (a frame push: every call; a tail
   call; a BRANCH_BACK, LOOP_REPEAT, LOOP_ARRAY or UNWIND that keeps the
   frames; the task primitive `core.task_transfer`), or moves the top
   frame forward or pops frames; along any stretch of a run without a
   repeat point at most `frames * (2C + 1)` instructions execute (`C`
   the length of the bytecodes, `frames` the frame count at the start of
   the stretch). Which repeat points read the preemption flag is not part
   of this theorem but of the run-level ones below: calls, tail calls and
   BRANCH_BACK do (each read is a ghost event of `view::ReadLog` with a
   verified contract at its read site since branch proofs/cpu-gaps; that
   every checked point of a run comes with such a read, in its own
   iteration of `run_loop`, is a theorem since branch
   proofs/cpu-read-coverage, 2026-12-03: `theorem_checked_ops`,
   `theorem_run_checked_reads`, below and 1.2; the list of handlers in 1.2
   is documentation, not a premise); LOOP_REPEAT and LOOP_ARRAY do not, and
   until branch fix/loop-preemption an accepted program could loop on
   them forever without reading it (section 7, item 12). Since that
   branch (2026-11-30) the verifier requires a loop step's target to be
   an INVOKE_BLOCK (`verifier::loop_calls`), and the loop steps are no
   longer repeat points of their own (`theorem_loop_calls`,
   `theorem_cpu_step_checked`, `theorem_cpu_quiet_checked`): every taken
   loop step is followed by the block call, which pushes a frame or pops
   the loop's frame (every program the compiler produces meets the rule,
   at -O1 and -O2, with no compiler change: it emits a loop step only in
   `SmallInteger_.repeat` and `SmallArray_.do_`, targeting the call of
   the block parameter, and never inlines a block, so `10.repeat: sum +=
   it` is accepted and its block call is its checked point per iteration;
   section 7, item 12 lists every source loop form with its bytecode;
   branch fix/loop-forms, 2026-12-09), and along any stretch of a run
   without a *checked
   point* (a frame push, a tail call, a BRANCH_BACK keeping the frames:
   the points that read the flag) or an *unchecked point* (an UNWIND
   keeping the frames, `core.task_transfer`) at most `frames * (3C + 2)`
   instructions execute. Since branch proofs/cpu-gaps (2026-11-30) UNWIND
   is no longer an unchecked point (`theorem_cpu_step_bounded`,
   `theorem_cpu_quiet_bounded`): an UNWIND that moves its frame backward
   consumes an *own token* (a finally code's token whose pending
   unwinding is a branch to its own frame), and only a step that pops
   frames makes one, so along any stretch of a run without a checked
   point or a task transfer at most `frames * (4C + 3) + (C + 1) *
   stack` instructions execute (`stack` the stack height at the start).
   The task transfer is the only unchecked point left; one transfer is
   proved (`theorem_transfer_step`) to fail or raise (and then count as
   any other step), or to save the running task exactly and resume a task
   strictly below the measure of its own saved state. Since branch
   proofs/cpu-transfers (2026-12-01) the transfers between two checked
   points are bounded by a theorem over all tasks of the heap
   (`theorem_cpu_step_tasks`, `theorem_transfer_tasks`,
   `theorem_gc_tasks`, `theorem_cpu_quiet_tasks`): the measure `gpsi`
   (the running task's `psi`, plus `fw = 8C + 7` per frame above the
   bottom one of a method of arity 1, plus the same measure of every
   suspended task's saved state, `fw` for each task that never ran)
   strictly decreases at every transition that is not a checked point,
   task transfers and task creation included, and collections do not
   increase it; so along any stretch of a run without a checked point at
   most `gpsi(start) <= (12C + 10) * F + (C + 1) * W + (8C + 7) * T`
   instructions execute (`F`, `W` the frames and stack words of the
   running task and of the suspended tasks in the heap at the start, `T`
   the tasks there that never ran). Tasks created during the stretch add
   nothing: `core.task_new` succeeds only in a frame of arity 1 (the
   verifier) above the bottom one, and returns from it, which pays `fw`.
   Since branch proofs/cpu-run-level (2026-11-30) the bound is a theorem
   about `run_loop` itself (`theorem_run_bounded`,
   `theorem_run_preempted`, from the loop's invariant `run_inv`): every
   handler's contract says that a step that is a checked point and
   continues read the preemption word and found no request (the reads are
   events of `view::ReadLog`), and that a step that executes no
   instruction only grew the stack, after which the instruction has the
   room it checks. Hence, at every point of a run, since the last read
   that found no request (index `lf` in the log; `tm` the machine its
   iteration left, which executes at most one more instruction after the
   read) the core has executed at most `psi(tm) <= frames * (4C + 3) +
   (C + 1) * stack` instructions in at most `2 * psi(tm) + 1 + nd`
   iterations of the loop, unless a task transfer ran; every read after
   `lf` found a request. Since branch proofs/cpu-transfers
   (`theorem_run_bounded_tasks`, `theorem_run_preempted_tasks`) without
   that exception: at most `gpsi(tm) <= tasks_bound(tm)` instructions in
   at most `2 * gpsi(tm) + 1 + nd` iterations, task transfers and task
   creation included. Since branch proofs/cpu-read-coverage (2026-12-03)
   the reads at the checked points are a stated conclusion as well, not
   only a step inside the proof of `run_inv`: at the head of every
   iteration of `run_loop` (a second loop invariant, `run_reads`), every
   transition of the run so far that is a checked point (not a task
   transfer) came with a read of the preemption word in its own iteration
   that found no request, unless that iteration only collected and grew
   the stack (no instruction ran; it runs again later)
   (`theorem_run_checked_reads`); and a checked point happens only at a
   call (lazy global, INVOKE_STATIC, INVOKE_BLOCK, TRY, virtual call or
   operator), a tail call or a BRANCH_BACK opcode
   (`theorem_checked_ops`). Both are exhaustive over the opcodes: the
   first rests on the verified contract of the dispatch itself
   (`step_r`'s, on every arm, both loop configurations), the second on
   the spec's opcode families. Corollary, with its hypothesis about the C++
   (H-store: once the scheduler stores the preemption marker, it becomes
   visible to the core and no C++ code writes another value into the word
   until the run returns): after the store `run_loop` returns within that
   many bytecode steps, each at most one primitive call. The core's own
   clear of the word is not part of the hypothesis since branch
   proofs/cpu-clear-discipline (2026-12-03; `theorem_clear_discipline`):
   in a run the core clears the word at most once, after the run's last
   read, which found a request, in the iteration that leaves `run_loop`
   with `RESULT_PREEMPTED`.
   The bound grows with the number of tasks in the heap at `tm` (each
   suspended task's frames and words, `fw` per task that never ran);
   that number is limited by the process' heap (every task is two heap
   objects), which is not part of this theorem (clause 10 and roadmap
   14 (c)). Named exceptions (1.2): `nd`, the retries of a double operator whose fallback call
   grew the stack after its allocation failed (0 under the hypothesis
   H-room that the collector keeps a call's room when it shrinks a stack,
   which `Stack::shrink_v2_for_gc` does); a primitive's own running time.
9. **Messages: bounded mailbox** (since 2026-11-30, branch
   proofs/resource-bounds; ESBMC jobs `mailbox-quota-*`, both word
   sizes, by induction over the operations; at 64 bits the base case and
   two of the three inductive-step jobs run in the slow tier, which the
   gate does not run, see "Mailbox jobs"). In every reachable state of
   a process' mailbox its counters are the charges of the queued
   messages, the messages of each messaging-restricted sender group
   number at most that group's quota and, if the receiver has mailbox
   quotas, at most the receiver's quota (count and bytes; one share per
   sender group and receiver, freed with its last message), the
   restricted messages of all groups together number at most
   `RECEIVER_FACTOR - 1` (3) times the receiver's quota where it has one
   (count and bytes, each on its own; at a receiver without quotas
   nothing bounds them together), and the whole mailbox is within the receiver's quotas times
   `RECEIVER_FACTOR` (4) plus the error replies' allowance (8 replies),
   under hypotheses stated in 1.2.
10. **Heap: the bound** (since 2026-12-03, branch proofs/heap-bound;
   Verus `theorem_process_heap_bound`, `verified/core/src/quota.rs`, both
   word sizes). In every run of *P* (at its start and when it is preempted
   or yields, and inside the run after every instruction: the run loop's
   invariant), the process heap with a quota `M > 0` (the policy's
   `max_heap_bytes`) holds at most `max(M, 1 page)` bytes of old-space and
   new-space (copying-space) pages plus external memory charged to it, and
   at most `M` when `M` is at least a page (the slack `max(0, 1 page - M)`
   is the initial page). The heap view carries the C++ counters as ghost
   state and `Machine::refines` their invariant; no verified code changes
   them (the core holds no permission for those words), and every C++
   call that may is contracted to keep the invariant (the accounting
   clause), which is not assumed alone: the ESBMC jobs below prove it of
   each C++ entry point, for the default build (`heap-quota-*`) and for
   the proved collector's configuration TOIT_SANDBOX_RUST_GC
   (`heap-quota-rust-*`, since branch proofs/heap-bound). What the bound
   rests on, beyond the contracts of 1.2: for the default (generational)
   collector the residual H-GC, its memory safety (since branch
   proofs/h-gc-default its changes of the counters are machine-checked:
   the access check `counter-access` that only the listed functions write
   the counters, and the ESBMC jobs `heap-quota-gc-*` on the real
   collection driver over the real chunk lists, bounded; 1.2); for
   TOIT_SANDBOX_RUST_GC the collection's contract H-GC-R (a full
   collection adds no page: proved of the compacting collector, `tn <= nf`,
   Verus, `verified/gc` `entry::collect_inplace`, and structural for a
   sweep, which keeps a subset of the table's pages; in a VM built with
   TOIT_SANDBOX_RUST_GC_GEN (hosts) a minor collection adds up to
   min(2 nf, 64) spare pages, admitted together against the quota and the
   floor's room before the call, which H-GC-R's subset form does not
   describe: UNPROVED, reviewed only, section 2.8; the C++ glue around the
   collections is reviewed only since 2026-12-26, when its model-checker
   jobs `gc-rebuild-*` were removed, except the finalizer node glue,
   ESBMC `gc-nodes-*`, bounded; section 2.8; that no other code of this configuration writes the
   counters is the access check `counter-access` too, since branch
   proofs/review-mainline); the
   configuration hypotheses H-CFG, H-SIM (hosts) (H-ROOM, the trusted heaps'
   room, is not needed since 2026-12-26: `rust_gc_adjust_limit` adds no room). Outside the bound: the generational collector's
   to-space (the per-heap spare page on hosts, the VM-wide one on devices:
   one page, never charged), chunk descriptors, page metadata, the proved
   collector's tables and the VM finalizer nodes of external objects
   (malloc). The callable finalizer nodes (`add_finalizer`: Toit
   finalizers and weak maps) are inside it since branch
   proofs/uncharged-memory: charged to the external memory while they
   exist (1.2, heap jobs, NODE; before, a program that dropped the objects
   held one node per call outside the quota, without bound: section 7,
   item 17).
   Its C++ part, **the accounting invariant** (since 2026-11-30, branch
   proofs/heap-accounting; ESBMC jobs `heap-quota-*`, both word sizes,
   by induction over the heap's entry points; the C++ part (a) of the
   heap plan). In every reachable state
   of a process heap with a quota `M > 0` (the policy's `max_heap_bytes`)
   the external counter is the sum of the live external registrations,
   the pending limit and the limit are at most `M`, and the old-space and
   new-space pages plus the external bytes are at most `max(M, 1 page)`
   (the initial page; since 2026-12-01, branch fix/receive-quota, section 7
   item 15; before, `max(M, 2 pages)`); and a sandbox's page or external
   allocation succeeds only with the floor plus the growth headroom left
   free. Under hypotheses stated in 1.2. A received message's out-of-line
   blocks are charged at receipt like an external allocation (since
   2026-12-01, branch fix/receive-quota: `Process::adopt_external_allocations`;
   before, they were adopted unchecked and the jobs assumed it, hypothesis
   H-RECV, now gone; section 7, item 14). A sandboxed container is started
   only when the free system heap the VM read keeps the floor, the growth
   headroom and the start bytes (the start mark, job `sandbox-start`, all
   five configurations, since 2026-12-03; 1.2).

Clause 7 is its own Verus theorem (`theorem_process_program_heap`,
`verified/core/src/readonly.rs`), under the hypotheses of
`theorem_process_image`. Clause 10's bound is its own Verus theorem
(`theorem_process_heap_bound`, `verified/core/src/quota.rs`), under the
hypotheses of `theorem_process` (the accounting clause is part of the
contracts it rests on); its C++ part is the ESBMC jobs of 1.2.
Clauses 1, 2, 4 and 6 are one Verus theorem, `theorem_process`
(`verified/core/src/process.rs`, listed in `verified/THEOREMS.txt`;
clause 6 is its conclusion `prim_listed` together with the
preconditions `prim_allowed` of the core's only two ways to run a
primitive, `primitive::gc_call_primitive` and `prims::call`, which Verus
proves at every call).
Clause 3 is not a separate theorem: it is what Verus establishes for
every verified exec function, among them `step::run_loop`, whose contract
`theorem_process` uses. Clause 5 is part of `accepts`.

The hypotheses of the theorem are contracts of the code around the core:
the loader's (`theorem::loaded`; since format note 24 derived, see
`theorem_process_image` below: what remains assumed is the verdict
record's meaning and the C++ initial state), the scheduler's and
collector's between runs (`theorem::resumed`), and, inside `run_loop`'s proof, the leaf
contracts of the C++ calls a run makes (allocation, stack growth,
exception allocation, C++ primitives, each stated as an instance of a
spec transition). Section 2 lists them and what they rest on.

### 1.2 The statements, exactly

The definitions below are the Verus text, paraphrased only where the
paraphrase is a direct reading.

**`accepts(p, c, trusted)`** (`verified/spec/src/v2/verifier.rs`): the
abstract program `p` is well formed (`wf_program2`), its tables are
consistent with certificate `c` (`tables_ok`: certificate sizes, selector
representatives, dispatch entries, method table, interface-check
offsets, the builtin classes and entry points the machine uses), every
method satisfies the per-instruction rules against its stack maps
(`method_ok`), and the unchecked mode is used only if `trusted`.
On the device, `image::verify_image` (a verified exec function in the
spec crate, format note 24) returns `V_ACCEPTED` only if `image_ok(start,
s, trusted, pa)` holds for the image bytes `s` after the allocation
header: some layout, abstract program `ap`, program heap `heap0`,
initial globals and object addresses are exactly what the bytes mean
(`image_rel`: the tables, builtin ids, roots, literals and globals read
in place, every reachable object decoded as the core's heap model reads
the same memory), and some certificate `c` with the program's global
count and the policy's primitive table `pa` satisfies `accepts(ap, c,
trusted)`, with `loaded_ok(ap, c, heap0, globals0)`, `table_ok` and the
builtin roots' kinds (`roots_ok`). The certificate check inside it is
`cert::verify_shipped` (the single-pass checker `v2::walk`). Until format
note 24 the abstract program was the view of a copy that plain Rust
(`from_vm.rs`) built from tables C++ computed. `accepts` takes a PRIMITIVE
only for a primitive that table lists (`prim_listed`: allowed with the
method's arity, denied, or absent).

**`loaded_ok(p, c, heap0, globals0)`** (`verified/spec/src/v2/sound.rs`):
the program heap is well formed (every object's class exists, instances
have their class's field count, contents are values, no suspended stack
or task objects, strings are valid UTF-8), it has fewer than 2^29
objects, the roots and literals are values of it, and the globals are
values. vmverify's `x_loaded_ok` decides exactly this (a verified exec
function).

**`wf(p, c, s)`** (`sound.rs`, the invariant of the soundness proof): the
heap is well formed (including suspended tasks, each of which satisfies
the task invariant at a `task_transfer`), the globals have the
certificate's count and are values, the roots and literals are values,
every frame's slots conform to the stack map at its current offset,
block references point to live block slots, handlers and finally
records are well formed, and the running task's stack field refers to a
stack object.

**`Machine::refines(p)`** (`verified/core/src/exec.rs`): the concrete
machine represents its ghost state `g`: the object-stack words are the
encodings of `g.stack` under the heap model's addresses (a finally
code's pending unwinding included: two token slots, format note 23), the
frame records encode `g.frames` with their try-block flags, the globals are the encodings of `g.globals`, the heap model
(`heap_model_ok`: one distinct tagged address per object, class and body
agree) is `g.heap`, read-only objects are exactly those in the
program-heap address range, the program tables are related to the
abstract program (`prog_rel`), and the cached top-frame registers agree.
**`Machine::inv(p)`** is `refines(p) && accepts(ap, cert, trusted) &&
wf(ap, cert, g)`: the run loop's precondition.

**`advances(ap, g0, g1)`** (`verified/core/src/step.rs`): `g1 == g0` (the
instruction did not run: preemption, stack growth before a call), or
`g1` is what an outcome of `g0` continues in (`theorem::outcome`: the
step; a raise completed by `prim::raised`; a completed PRIMITIVE step,
i.e. any heap and result the primitive's contract allows; a resource
throw), or such a step with garbage collections (`gc::gc_steps`) before
and after it. **`reaches(ap, g0, g1)`** is the reflexive transitive
closure of `advances`.

**`gc_steps(ap, s, s2)`** (`verified/spec/src/v2/gc.rs`): any number of
collections. One collection may reset weak maps and null values of
their backing arrays (a superset of what the C++ weak processing does),
then renames the live objects to `0..n` (the live set contains the
state's roots and is closed under references) and drops the rest;
nothing else changes. Collections keep `wf` (`lemma_gc_steps_wf`).

**`run_post(p, m0, m1, r, e)`** (`step.rs`): if the run returns
preempted or yielded, `m1.inv(p)` and `reaches(ap, m0.g, m1.g)`
(`run_states`); and if it ended with a stuck report (`e` is
`RunEnd::Stuck(reason)`, the ghost third result of `run_loop`: the
reason the one `V2_REPORT_STUCK` call of a run passes), the result is
`(RESULT_TERMINATED, 1)` and `stop_ok(p, reason)`: the reason is the
resource limit `stuck::LIMIT`, or `stuck::FATAL` for a program heap
whose address range wraps around (`!ro_ok(p)`, checked before the first
instruction; the C++ loader never makes one). So a run never stops on a
stuck state of the spec (since 2026-11-26, branch prims/trust-round;
before, only `step_post` said so, roadmap item 5). The run loop
(`step::run_loop`, `requires old(m).inv(&env.p)`, `ensures
run_post(&env.p, *old(m), *final(m), (r.0, r.1), r.2@)`) is a verified
exec function; every other result ends the process (an exit of a step:
`RunEnd::Exit`). The theorems between runs use `run_states`.

**`theorem_soundness`** (`verified/spec/src/v2/theorem.rs`): if
`accepts(p, c, trusted)`, `!p.unchecked`, `loaded_ok(p, c, heap0,
globals0)` and `reachable(p, heap0, globals0, s)`, then the step from
`s` is not stuck, no completion of a PRIMITIVE step from `s` is stuck,
no outcome of `s` is stuck or an uncompleted raise,
`machine_objects_ok(p, s)`, and a PRIMITIVE step names a primitive the
certificate's table lists (`prim_listed`; the completions of a PRIMITIVE
include `prim_denied`, the PERMISSION_DENIED failure of a denied
primitive). `reachable` is a run of `transition`s
(outcomes that continue, within the memory bound `small`) **without
garbage collections**. `theorem_soundness_split` is the same for the
streaming checker's certificate representation; `lemma_split_complete`
shows that representation loses nothing.

**`theorem_first_run`, `theorem_next_run`** (`verified/core/src/theorem.rs`):
`loaded(p, m, heap0, globals0)` implies `m.inv(p)` and
`reaches(ap, initial_state, m.g)`; and if `m0.inv(p)`,
`reaches(ap, s0, m0.g)`, `run_post(p, m0, m1, r)` with `r` preempted or
yielded, and `resumed(p, m1, m2)`, then `m2.inv(p)` and
`reaches(ap, s0, m2.g)`.

**`theorem_process`** (`verified/core/src/process.rs`, added with this
document): for machines `ms[0..n]` (the start of each run), `es` and
`rs` (the end and result of each run) with
* `loaded(p, ms[0], heap0, globals0)`,
* for every run `i < n - 1`: `ms[i].inv(p) ==> run_states(p, ms[i], es[i], rs[i])`
  (the states part of `run_loop`'s contract `run_post`), `rs[i]`
  preempted or yielded, and
  `resumed(p, es[i], ms[i + 1])`,
* `!p.ap.unchecked` (implied by `accepts` for every untrusted program),

every `ms[i]` satisfies `inv(p)`, its state is reached from the initial
state (`reaches`), and that state has the five properties
`theorem_soundness` gives a reachable state. Since 2026-11-26 `loaded`
also says that the policy table the core reads (`Program::policy`) is the
certificate's primitive table (`policy_rel`), and `inv` carries it. Before this theorem, the
composition over any number of runs was stated only in prose
(theorem.rs: "for any number of runs and steps"), and
`theorem_soundness` covered only collection-free runs; the bridge is
`wf`, which `inv` carries and collections keep. The theorem adds no
trusted item; `process.rs` is deliberately not an input of the
verification epoch, so it does not invalidate installed verdicts.

**`theorem_process_image`** (`verified/core/src/process.rs`, format note
24): `theorem_process` with the hypothesis `loaded` replaced by
`loader::from_image(p)` and `loader::started(p, ms[0])` (and `!p.trusted@`
for `!p.ap@.unchecked`). `from_image(p)` is what `loader::load_accepted`,
the core's loader, ensures: the core's tables are views of the image
bytes `p.img@` at the offsets of their layout, and its abstract program,
certificate and mode are a witness of `image_ok` of those bytes for the
policy table the core reads; `load_accepted` gets `image_ok` from
`loader::Recorded::untrusted`, the trusted meaning of the verdict record.
The core loads the program once per process group (`loader::prepare`)
and every entry runs the program of the group's load record
(`loader::recall`), which carries `from_image` (and the mode) as its
proved type invariant (format note 24, "The load record").
`started(p, m)` is the C++ contract of the initial state: the machine
represents `initial_state` of the witness's program, heap and globals
(`refines` without `prog_rel`) and the heap model's first objects are the
program heap at the image's addresses. `loader::theorem_loaded`
(`from_image ∧ started ⟹ loaded`) proves `prog_rel` (`lemma_prog_rel`),
`accepts`, `loaded_ok` and `policy_rel` from them.

**`theorem_process_program_heap`** (`verified/core/src/readonly.rs`,
branch proofs/read-only-theorem, 2026-11-29): under the hypotheses of
`theorem_process_image` (`scheduled`, `from_image(p)`, `started(p,
ms[0])`, `!p.trusted@`), for every run `i`,
`program_heap_kept(p.wit@.heap0, ms[i].g@)` and every program-heap object
of `ms[i]` lies in the program-heap address range (`in_ro`), and the same
for `es[i]`, the machine a run returns with when the process continues.
`program_heap_kept(h0, s)`: `h0.len() <= s.heap.len()`, `s.heap[k] ==
h0[k] && s.heap[k].ro` for every `k < h0.len()`, and every value an
object `k < h0.len()` holds (`gc::obj_vals`) is a smi or the id of an
object `id < h0.len()` that is read-only (`ph_ref`).
`theorem_program_heap_reached` is the same for every state the spec
reaches (`reaches`, so every intermediate state of a run, not only the
states between runs) from the initial state of a program heap with
`program_heap_ok` (its objects read-only, neither suspended stacks nor
tasks, their values smis or ids of its objects; `lemma_program_heap_ok`
derives it from `from_image`: `image::obj_at` decodes every object as
read-only, `loaded_ok` gives the rest). The proof is an invariant over
`reaches` ("the heap starts with `heap0`, unchanged"), one lemma per
transition kind: the step (`lemma_step_ro`: its stores are guarded by
`field_writable`, `is_ro` or `fast_at`'s `ro` checks, its other heap
change is allocation), a primitive's return (the clause `h[i].ro ==>
h2[i] == h[i]` of `prim_heap_ok`, with `h.len() <= h2.len()`: the one
per-primitive fact it consumes), the task primitives (they write the
running task and its stack object, which the program heap does not
contain), raises (`heap_extended` keeps the old heap as a prefix),
resource throws (no heap change), and collections (`v2::gc::collection`:
weak processing changes only mutable objects, the compaction keeps the
ids of read-only objects, and a program-heap object refers only to
those). It holds for both collectors, since both are seen only through
`gc_steps`. No new trusted item or assumption; `readonly.rs`, like
`process.rs`, is not an epoch input. What it does not say: that every
read-only object is in the program heap. The spec's primitive contract
does not constrain the `ro` flag of the objects a primitive creates
(nor does `heap_extended`), so the spec does not exclude a new
read-only object outside the program heap; the machine allocates none
(section 5, item 4a).

**`theorem_process_heap_bound`** (`verified/core/src/quota.rs`, branch
proofs/heap-bound, 2026-12-03; clause 10). Definitions: `HeapAcct` is
the ghost record of the C++ heap's counters (`old`, `new`: the bytes of
the old space's and the new or copying space's pages, `Space::size`;
`ext`: `ObjectHeap::external_memory_`; `reg`: the sum of the accounting
sizes of the live registrations; `limit`, `pending`: `limit_`,
`pending_limit_`; `max`: `max_heap_size_`, the policy's `max_heap_bytes`, 0
for none; `page`: `TOIT_PAGE_SIZE`), carried by the heap view
(`view::Heap::acct()`). `acct_ok(a)`: `page > 0` and, for `max > 0`,
`ext == reg`, `pending <= max`, `limit <= max`, the counters
non-negative, `old + new + ext <= quota_bound(a)` (`max(max, page)`), `old`
and `new` multiples of the page: heap_quota.h's (A) to (D).
`heap_bounded(a)`: for `max > 0`, `old + new + ext <= max(max, page)`,
and `<= max` when `max >= page`. The theorem: with the hypotheses of
`theorem_process` (`scheduled`, `loaded`, `!unchecked`), for every run `i`,
`heap_bounded(ms[i].heap.acct())` and, if the run ended preempted or
yielded, `heap_bounded(es[i].heap.acct())`; `lemma_inv_heap_bound`: every
machine with `Machine::inv` (the run loop's invariant: after every
instruction) is bounded. The proof is `theorem_process`'s induction:
`acct_ok` is a conjunct of `Machine::refines` and of `prims::heap_inv`.
Where it comes from: (1) no verified code changes the counters: every
verified mutator of the heap view ensures `final(self).acct() ==
old(self).acct()` (proved), and the machine's own updates leave the view
(`Machine::same`, `local_step`, `heap_only` carry the equality); the core
holds no permission for the counters' words, and its inline allocation
(`Runtime::bump`) moves the new space's top inside its window; (2) the
accounting clause of the contracts at the C++ boundary: every contract
that ensures `refines` (the allocation, raise, stack-growth and primitive
seams, `theorem::resumed`, the run's entry machine) states `acct_ok`
after, having required it before; `loader::started` states it of a new
process (an explicit conjunct); the five `ffi::Allocator` contracts state
`acct_ok(old) ==> acct_ok(new)` (an explicit clause, CONTRACTS.toml
"accounting"), and their out-of-memory clause (`*final(heap) ==
*old(heap)`) now covers the counters too. The clause is backed by the
ESBMC jobs (below, "Heap jobs"): each C++ entry point the calls are made
of keeps (A) to (D) from any state that has them (`heap-quota-grow`,
`-external`, `-refund`, `-limit`, `-receive-admitted`; with
TOIT_SANDBOX_RUST_GC `heap-quota-rust-grow`, `-external`, `-step`), a new
process has them (`heap-quota-run`, run for the default build only; for
the proved collector's it is by review, "Heap jobs" below), and a failed allocation changes no
counter (the property "a failed allocation leaves the counters as they
were", since branch proofs/heap-bound). Not machine-checked: that each
C++ call is a sequence of those entry points (the seams' bodies:
`toit_v2_allocate_*`, `toit_v2_grow_stack`, the C++ primitives of the
untrusted set, the scheduler and the collector between runs; the same
reading as the read-only clause's, section 2.4) and the interpretation of
the ghost record as the C++ counters at each call. No new trusted item,
`assume` or `external_body`: the counters a heap view starts with are
`quota::counters()` (`Ghost(arbitrary())`, a verified function); the
clause extends the text of existing contracts (TRUSTED.md section 6,
"Heap accounting"). `quota.rs` is not an epoch input; `exec.rs`, `view.rs`, `ffi.rs` and `loader.rs` are: new epoch 4347fb1f (c5ae707e before the merge of wip/collector-proofs) (ghost state only: the device core is the same code, the thumbv7m object of verified/vmverify/staticlib, device profile, both loop configurations, identical in its normalised disassembly with and without this branch, compared against wip/collector-proofs 24dbaad4e).

**`theorem_cpu_step`, `theorem_cpu_quiet`** (`verified/core/src/cpu.rs`,
branch proofs/resource-bounds, 2026-11-30; clause 8). Definitions:
`work(p, s)` is the sum over the frames `fi` of `(C + 1) + (C -
wpos(s, fi))`, where `C = p.bytecodes.len()` and `wpos` is the frame's
position (`v2::sound::fbci`: the top frame's bci, else the return address
of the frame above) clamped to `0..=C`; so `0 <= work(s) <= frames *
(2C + 1)` (`lemma_work_bound`). `forward(s, s2)`: same frames, larger
bci; `pops(s, s2)`: the frames of `s2` are a strict prefix of those of
`s`; `repeat_point(p, s, s2)`: a frame pushed (`s2`'s frames are `s`'s
plus one), or `cur_op(s)` a tail call (INVOKE_STATIC_TAIL,
INVOKE_LAMBDA_TAIL, INVOKE_INITIALIZER_TAIL) with all frames but the top
kept, or `cur_op(s)` one of BRANCH_BACK, BRANCH_BACK_IF_TRUE/_FALSE/
_IF_NOT_NULL, BRANCH_BACK_S, LOOP_REPEAT, LOOP_ARRAY, UNWIND with the
frames kept, or the step is the PRIMITIVE `core.task_transfer`.
* `theorem_cpu_step`: if `accepts(p, c, trusted)`, `wf(p, c, s)`,
  `outcome(p, s, o)` (the step, its completed raises, every completion
  of a PRIMITIVE, the resource throws) and `continues(o, s2)`, then
  `repeat_point(p, s, s2) || forward(s, s2) || pops(s, s2)` and
  `repeat_point(p, s, s2) || work(p, s2) < work(p, s)`.
* `lemma_advances_quiet`: every step of the run relation `advances` from
  such a state is `quiet` (collections only, or collections around a
  transition that is not a repeat point) or has a repeat point between
  its collections; `lemma_quiet_advances`: a quiet step is an `advances`
  step. Collections keep `work` (`lemma_gc_work`).
* `theorem_cpu_quiet`: for a sequence `tr` of states, all `wf`, each step
  `quiet`, the steps that execute an instruction (`instr_steps`: those
  that are not collections only) number at most `work(tr[0]) <=
  tr[0].frames.len() * (2C + 1)`.

No hypothesis beyond the program's acceptance and `wf` (the states of
every run satisfy it: `inv`); no executable code changed; not an epoch
input. Non-vacuity: removing UNWIND, LOOP_REPEAT or the task transfer
from `repeat_point`, or HASH_FIND's forward miss from the instruction
facts, makes the step theorem fail; `assert(false)` fails.

What it does not say, and the bridge to the core. Until branch
proofs/cpu-gaps this was by inspection of the handlers: the preemption
word has no contract (`view::Preemption::word` is `external_body` with no
`ensures`, environment nondeterminism), so no proof could observe a read
of it. Since that branch (2026-11-30) every read is a ghost event with a
verified contract, without a new trusted item: `view::ReadLog` (a tracked
struct, nothing at run time) holds the reads in order (`reads()`, whether
each found preemption requested); its field is private and `new` makes it
empty, `word` is private, and the only functions that read it are
`Preemption::requested(log)` and `Preemption::word_read(log)`, verified to
append exactly that read (`requested_unlogged` has `requires false`, for
the run loop of programs that were not accepted, `machine.rs`, outside
`verus!`; verified code cannot call it). `step::run_loop` makes the log
and hands it down. The read sites' verified contracts (`step::read_once(l0,
l1, r)`: `l1 == l0.push(r == Exit(RESULT_PREEMPTED))`, one read, and the
step leaves the run loop exactly when it found a request):
`calls::Machine::push_call` (`read_once`), `tail::Machine::replace_finish`
(`read_once`), `unwind::op_try` (with room for the call, not stuck:
`read_once`), `rcalls::call_fast` (one read appended; the fast path only
when it found no request), `step::step_r` and `step::step_c`/`step_cold`
(at a BRANCH_BACK opcode, `back_raw(op)`: `read_once`). Mutants (all
failed as they must): the read removed from `push_call`, from a
BRANCH_BACK arm, from `op_try`; `call_fast` reading twice; `call_fast`
calling `word` (does not compile: private). That every checked point of
the spec theorems passes through one of these contracts was not
machine-checked until branch proofs/cpu-run-level (2026-11-30), which
proves it for every handler (`step::read_post`) and turns it into a
theorem about `run_loop` (`theorem_run_bounded`, `theorem_run_preempted`,
below); since branch proofs/cpu-read-coverage (2026-12-03) it is also
stated in the spec's terms, as a conclusion about every iteration of a
run (`theorem_checked_ops`, `theorem_run_checked_reads`, below). The list
below says which handler reaches which; it is documentation, and no proof
relies on it (the dispatch's contract covers every opcode):
* A frame push reads the preemption word: the machine handlers through
  `calls::Machine::push_call` (INVOKE_STATIC, INVOKE_VIRTUAL*, the
  operators' fallbacks, INVOKE_BLOCK, lazy globals; checked right after
  the push), TRY (`unwind::op_try` after `enter_try_block`), and every
  register-path push (`rcalls::push_call` at its 7 call sites in
  `rcalls`, `rblocks`, `rfields`, `rnonlocal`) behind `rcalls::call_fast`,
  which reads the word and takes the slow path, which checks again, when
  preemption is requested. Tail calls: `machine::replace_frame` and
  `tail.rs` (`preempt_point`), `rblocks` behind `call_fast`. BRANCH_BACK
  opcodes: `step::step_r` (opcodes 85 to 88, 118) and the checked loop.
* LOOP_REPEAT and LOOP_ARRAY (`rloops.rs`, `machine::c_loop_*`) do not
  read it. The compiler's loops call the block on every iteration
  (`src/compiler/byte_gen.cc`: the step branches back to an INVOKE_BLOCK).
  Until branch fix/loop-preemption the verifier did not require it: a
  program whose loop body is `POP 2; LOAD_SMI_0; STORE_LOCAL 1`
  (resetting the counter) before `LOOP_REPEAT` was accepted and never
  read the flag (repro: `/home/flo/work/opentoit-sandbox-artifacts/
  resource-bounds/loop-repro/`: a BRANCH_BACK loop is killed at once with
  EXIT-CPU-BUDGET, the LOOP_REPEAT loop ran until `timeout` after 30 s
  at 100% CPU). Since then (2026-11-30) `instr_ok` requires the
  instruction at the step's target to be an INVOKE_BLOCK
  (`verifier::loop_calls`; the exact rule: for a LOOP_REPEAT or
  LOOP_ARRAY at offset `off` of method `m` with distance operand `back`,
  `off - back >= 0` and `op_of(p, m, off - back) == INVOKE_BLOCK`).
  Nothing can run between the taken step and that call (the target is the
  call itself). `theorem_loop_calls` (`cpu.rs`): for an accepted program
  and a well-formed state at a loop step, a transition that does not move
  forward keeps the frames and lands at an INVOKE_BLOCK (`at_call`), and
  every transition from there, after any collections, pushes a frame or
  pops the loop's frame (`lemma_block_outcome`: the block call, or a
  raise: too few arguments, a broken block, stack overflow, out of
  memory). `theorem_cpu_step_checked`: every transition of a well-formed
  state of an accepted program is a checked point, an unchecked point, or
  strictly decreases `phi` (per frame `(2C + 2) + (C - position)`, minus
  `C + 1` at an INVOKE_BLOCK); `theorem_cpu_quiet_checked`: along steps
  without either point (loop steps included) at most `phi(tr[0]) <=
  frames * (3C + 2)` instructions execute. The compiled shape: the 1,234
  loop steps of 617 programs compiled in format 2 (every test and sandbox
  test that compiles, the host system images, tools) all target an
  INVOKE_BLOCK (`opentoit-sandbox-artifacts/resource-bounds/loop-scan.txt`;
  two per image: the compiler emits a loop step only in the library's
  `int.repeat` and `Array_.do_`, from one place, `byte_gen.cc`). Every
  source loop form (`repeat` in all its variants, `do` on every
  collection, `for`, `while`) compiles, at -O1 and -O2, to a call of
  those methods with a block, which is its own method and never inlined,
  or to a BRANCH_BACK loop; the table is in section 7, item 12 (branch
  fix/loop-forms, 2026-12-09; `tests/sandbox/loop-forms-test.toit`,
  `loop-forms-opt-test.toit`, `quota-run-time-loop-forms-test.toit`: a
  sandbox spinning in any of 16 forms is killed at a 20 ms run-time
  limit).
  Regression battery `review/red-team/round6` (section `redteam6-L`), and
  `tests/sandbox/quota-run-time-repeat-test.toit`, `-do-test.toit` (nested
  compiled loops are killed at a 20 ms run-time limit).
* UNWIND reads no flag. It moves its frame backward only when it resumes
  a non-local branch to its own frame; such a token is made only when a
  try block's frame is popped (`enter_finally`), and the target height is
  below the token (`pending_ok`). Proved since branch proofs/cpu-gaps
  (2026-11-30; `cpu.rs`, `cpu_tokens.rs`, proof only, not epoch inputs).
  Definitions: `home(v)` of a token `Token(second, d, g, h)` is `h + 1`
  (first word) or `h + 2` (second word); an *own token* is a first word
  whose pending unwinding is `Pending::Branch(f, _, _)` with `f == g`;
  `own_at(st, x)`: slot `x` of `st` holds an own token with `home == x`;
  `tb(s)` the number of such slots of `s.stack`; `psi(p, s) =
  work_w(s, 3C + 3) - (C + 1 if at an INVOKE_BLOCK) + (C + 1) * tb(s)`
  (per frame `(3C + 3) + (C - position)`), so `0 <= psi(s) <= frames *
  (4C + 3) + (C + 1) * stack` (`lemma_psi_bound`).
  * `cpu_tokens::lemma_outcome_prov`: for `accepts`, `wf(p, c, s)`,
    `outcome(p, s, o)`, `continues(o, s2)` and not `transfer(p, s)`:
    if `s2` has fewer frames, every own token at home in `s2` but the one
    in slot `len - 3` (the token `enter_finally` makes) is the token of
    `s` in the same slot; if `s2` has the frames of `s`, every one is.
    The proof: a well-formed state keeps every token at its home above its
    lowest frame base and holds none in its heap, globals or constants
    (`lemma_tok_pre`, from `conf`); every value a step writes is a
    constant, a heap or global value, a copy of a stack slot of a live
    frame (whose home is its own slot), or `enter_finally`'s token
    (`lemma_out_prov`: one `reveal(step)` per opcode range, and the
    unwinding, the raises, the primitive completions, the resource throws
    and the collections by hand).
  * `cpu_tokens::lemma_unwind_back`: a transition of an UNWIND that keeps
    the frames and does not move forward has `tb(s2) + 1 <= tb(s)` (it
    consumes the own token in slot `len - 3` and cuts the stack below it).
  * `theorem_cpu_step_bounded`: for `accepts`, `wf(p, c, s)`,
    `outcome(p, s, o)`, `continues(o, s2)`: `checked_point(p, s, s2) ||
    transfer(p, s) || psi(p, s2) < psi(p, s)` (strengthens
    `theorem_cpu_step_checked`: the UNWIND disjunct is gone).
  * `theorem_cpu_quiet_bounded`: for a sequence `tr`, all `wf` and
    `small` (every state of a run is: `transition` requires it), each
    step `quiet3` (collections only, or collections around a transition
    that is neither a checked point nor a transfer; `lemma_quiet3_advances`:
    a step of `advances`): `instr_steps(p, tr, len - 1) <= psi(tr[0]) <=
    tr[0].frames.len() * (4C + 3) + (C + 1) * tr[0].stack.len()`.
  Non-vacuity (temporary mutants, all failed as they must): frame weight
  `3C + 2`; token weight `C`; no exception slot for popping steps in
  `out_prov`/`trans_prov`; `lemma_outcome_prov` without `!transfer`; a
  resume bound `psi(s2) + 100 < ...`; `assert(false)` in
  `theorem_cpu_quiet_bounded`. (Counting every branch token instead of the
  own ones also verifies: those too come only from `enter_finally`.)
* `core.task_transfer` (a C++ primitive completed by the machine) reads
  no flag. Earlier versions of this document argued that a transfer runs
  "the first instruction of a primitive method, entered only by a call"
  and so happens at most once between calls. That is not what the
  verifier checks: `post` accepts a PRIMITIVE at any offset where the
  stack height is the method's arity, so straight-line code such as
  `PRIMITIVE core.task_transfer; POP 1; PRIMITIVE core.task_transfer; ...`
  in two tasks alternates transfers without a call or a backward branch.
  It is still bounded: every transfer resumes a task four bytes after its
  own transfer PRIMITIVE. Proved since branch proofs/cpu-gaps:
  `theorem_transfer_step`: for `accepts`, `wf(p, c, s)`, `transfer(p, s)`,
  `outcome(p, s, o)`, `continues(o, s2)`: `psi(p, s2) < psi(p, s)` (the
  transfer fails, is denied, or raises) or (`resumes(p, s2)`: a stack
  object `Stack2(w, fr, b)` of `s2`'s heap with `psi(p, s2) < psi(p,
  saved_state(w, fr, b))` if `fr` is not empty, `psi(p, s2) <= 2 * (4C +
  3)` for a task that never ran; and `saves(s, s2)`: a stack object of
  `s2` holds `Stack2(s.stack, s.frames, s.bci)`).
* The measure of all tasks (branch proofs/cpu-transfers, 2026-12-01;
  `verified/core/src/cpu_tasks.rs`, proof only, not an epoch input).
  Definitions: `fw(p) = 2 * (4C + 3) + 1`; `nfr(p, fr, n)` the frames
  `fr[1..n]` (the bottom frame excluded) whose method has arity 1;
  `chi(p, s) = psi(p, s) + fw * nfr(p, s.frames, frames)`; the weight
  `sw(p, o)` of a heap object: `chi(p, saved_state(w, fr, b))` for a
  `Stack2(w, fr, b)` with frames, `fw` for one without (a task that never
  ran), 0 for every other object; `rid(s)` field 0 of the running task
  (`s.heap[s.task]`), the id of its stack object, whose contents are
  stale while it runs; `hs(p, s)` the sum of `sw` over `s.heap` without
  object `rid(s)`; `gpsi(p, s) = chi(p, s) + hs(p, s)`. Why `fw` per frame
  of arity 1: `core.task_new` has arity 1 and the verifier gives a
  PRIMITIVE the method's arity (`verifier::post`: `task_new` only in a
  method of arity 1, `task_transfer` only in one of arity 2); its success
  returns from its frame (from the bottom frame it ends the task,
  `return_from`'s `TaskReturned`), so the popped frame pays the new
  task's `fw`; a task that never ran resumes with two frames, the entry
  method's (bottom, not counted) and the transferring method's (arity 2,
  not counted), and `psi <= 2 * (4C + 3) < fw`.
  * `theorem_cpu_step_tasks`: for `accepts`, `wf(p, c, s)`, `small(s)`,
    `outcome(p, s, o)`, `continues(o, s2)`: `checked_point(p, s, s2) ||
    gpsi(p, s2) < gpsi(p, s)` (strengthens `theorem_cpu_step_bounded`: no
    transfer disjunct). The parts: `theorem_transfer_tasks` (same
    hypotheses and `transfer(p, s)`: `gpsi(p, s2) < gpsi(p, s)`; a
    successful transfer stores `Stack2(s.stack, s.frames, s.bci)` in the
    running task's stack object, which then weighs `chi(s)`, and resumes
    the target strictly below the weight of its own stack object);
    `lemma_trans_hs` (every other transition does not increase `hs`, or
    is `core.task_new`, which adds at most `fw` and pops a frame of arity
    1 above the bottom one); `lemma_out_heap` (every outcome of the step
    function keeps the stack objects, creates none and keeps the running
    task's field 0: one `reveal(step)` per opcode range; the program
    cannot write a task's machine-owned fields, `spec::field_writable`;
    `fast_at`'s stores replace arrays or byte arrays only,
    `lemma_fast_at_inert`); the raises (`heap_extended`), the primitive
    completions (`prim_heap_ok` keeps `Stack2` bodies and the task
    fields) and the resource throws by hand.
  * `theorem_gc_tasks`: for `wf(p, c, s)`, `small(s)`, `gc_steps(p, s,
    s2)`: `gpsi(p, s2) <= gpsi(p, s)`. Weak processing changes maps and
    arrays only; a compaction renames the stack objects' values (tokens
    and so `chi` unchanged) and keeps the live ones at the ids of the
    collector's bijection `back`, so the new sum is a sum over the
    distinct ids `back[k]` of the old weights, at most the whole sum
    (`lemma_ssum_le`; garbage stacks are dropped).
  * `theorem_cpu_quiet_tasks`: for a sequence `tr`, all `wf` and `small`,
    each step `quiet4` (collections only, or collections around a
    transition that is not a checked point; task transfers allowed;
    `lemma_quiet4_advances`: a step of `advances`): `instr_steps(p, tr,
    len - 1) <= gpsi(tr[0]) <= tasks_bound(tr[0])`, where `tasks_bound(s)
    = cbound(frames, stack)` of the running task plus, for every stack
    object but `rid(s)`, `cbound(|fr|, |w|)` for a suspended task with
    frames and `fw` for a task that never ran; `cbound(F, W) = F * (4C +
    3 + fw) + (C + 1) * W`. In words: `(12C + 10) * F + (C + 1) * W +
    (8C + 7) * T` with `F`, `W` the frames and words of the running task
    and of the suspended tasks with frames, `T` the stack objects without
    frames (detached stacks of finished tasks still in the heap count as
    well, until a collection drops them).
  Non-vacuity (temporary mutants, all failed as they must): a suspended
  task weighing `chi(saved) - 1` (a resumed task at its saved measure:
  `lemma_task_transfer_gpsi`); `fw = 2 * (4C + 3)`; tasks that never ran
  weighing 0 (dropped from the sum); the object after the running task's
  stack dropped from the sum; a weight that depends on an object id
  (`lemma_sw_ren`: collections rename); a frame of arity 1 weighing
  `fw - 1` (`theorem_cpu_step_tasks`, task creation); the running stack
  read from field 1; `assert(false)` after `lemma_transfer_tasks`; in
  `cpu_run.rs`, `assert(false)` in the two run theorems and `gmu` without
  the factor 2.
* The primitives' own running time is outside the step count (one
  PRIMITIVE is one step). Bounded today, primitive by primitive, by input
  size limits (heap objects at most the process heap: the heap quota;
  message size `max_message_bytes`), the CPU budget accounting of the
  long primitives (blit, `tests/sandbox/blit-cpu-budget-test.toit`,
  `blit-unbounded-work-test.toit`), the run-time kill at the next tick
  after the limit for a primitive that does not return
  (docs/sandbox-policy.md: "A kill takes effect when the running
  primitive returns"), and tests (`scheduler-starvation`: the longest
  primitives on 16 MB objects, 15 ms on the host). None of this is a
  theorem.
* The preemption request itself is a hypothesis about the C++ caller:
  that the scheduler sets the watermark the core reads
  (`Preemption::from_raw(c.watermark)` in `ffi.rs`), that a store to it
  becomes visible to the core's relaxed loads, and that the C++ does not
  clear it while the core runs (the core's own clear is proved to come
  only after the run's last read, on its way out: branch
  proofs/cpu-clear-discipline). Under these hypotheses, for every accepted
  program (since branch fix/loop-preemption), a preemption request is
  answered within `frames * (4C + 3) + (C + 1) * stack` bytecode steps of
  the running task (UNWIND included since branch proofs/cpu-gaps), each
  step at most one primitive call, plus what the task transfers add
  (bounded by the other tasks' saved measures: `theorem_cpu_quiet_tasks`
  since branch proofs/cpu-transfers). Since branch
  proofs/cpu-run-level this is a theorem about `run_loop` itself, with
  these hypotheses made explicit (next paragraph).

**`theorem_run_bounded`, `theorem_run_preempted`** (`verified/core/src/cpu_run.rs`,
`step.rs`; branch proofs/cpu-run-level, 2026-11-30; clause 8, roadmap
14c). Ghost code only: the device library's machine code is unchanged
(the disassembly of the core object is identical, thumbv7m, both loop
configurations; the codegen sections pass); no new trusted item, assume
or axiom; not an epoch input. Definitions (`step.rs`):
* `ran(g0, g1)`: an outcome `o` of a state `ga` (`theorem::outcome`)
  continues in `gb`, with collections from `g0` to `ga` and from `gb` to
  `g1` (one instruction ran). `retry_room(m)`: `m.top - m.ftop >=
  FRAME_WORDS + max_height + STACK_RESERVE`, one more at a TRY (the room
  `ensure_room` and `unwind::op_try` check). `grew(m0, m1)`: collections
  only from `g0` to `g1`, `!retry_room(m0)`, `retry_room(m1)` (the stack
  grew; the instruction runs again and then has its room). `dretry(m0,
  m1)`: collections only, `g0` at INVOKE_ADD/SUB/MUL of two floats
  (`prim::allocates_double`), `retry_room(m1)` (the double's allocation
  failed after a collection and the operator's fallback call grew the
  stack: a collection may shrink the stack, so the core's contracts do
  not exclude that this repeats; the C++ collector keeps the room,
  `Stack::shrink_v2_for_gc`).
* `step_post` (every handler's post) now also says: on `Next`, `ran ||
  grew || dretry` (roadmap 14c (ii); `grow` and `unwind::try_grow` give
  `grew`: they run only without the room and succeed only with it).
* `calm(m0, m1)`: `grew`, or `ran` at an instruction whose handler never
  reads the word (`cpu_run::nonread_op`: no lazy global, INVOKE_STATIC,
  INVOKE_BLOCK, TRY, virtual call or operator, tail call, BRANCH_BACK), or
  `ran` and not `cpu::checked_point(g0, g1)`, or `dretry`.
* `read_post(m0, m1, l0, l1, c)`: the log `l1` extends `l0` (`log_ext`),
  and if `c` is `Next`, some read appended found no request (`new_false`)
  or the step is `calm` (roadmap 14c (i): a checked point that continues
  has read the word and found no request). Every reading handler states
  it (`calls::do_invoke_virtual`, `fallback_src`, `blocks::op_invoke_block`,
  `globals::op_load_global_lazy`, `tail::op_invoke_*_tail`,
  `unwind::op_try`, `rcalls::op_invoke_static`/`_virtual`,
  `rfields::op_invoke_virtual_get`/`_set`, `rops::op_invoke_eq`/
  `_relational`/`_arith`/`rfallback`/`arith_double`, `rblocks::op_invoke_block`/
  `_static_tail`/`_initializer_tail`, `rarrays::op_invoke_at`/`_at_put`/
  `_size`, `rnonlocal::op_try`/`op_try_v`), and so do `step_machine` and
  `slow`; `step_r`, `step_c`, `step_cold` state `rread_post` (the same,
  or an instruction of `nonread_op` with the log unchanged, whose
  calmness `step_post` gives). Where a read finds a request the handler
  returns `RESULT_PREEMPTED`, except `rcalls::call_fast`, whose slow path
  reads again after its push; if that path cannot grow the stack, the
  call's resource throw (a raise, which pops frames: calm) continues the
  run, and the next read finds the request again.
* `cpu_run::lemma_nonread_outcome`: no transition of a `nonread_op`
  instruction is a checked point, except the task transfer (per opcode
  family one `reveal(step)`; raises, ALLOCATE's out-of-memory throw and
  the primitive completions by hand). `cpu_run::lemma_calm_mu`: from a
  machine with the invariant, a calm step ran a task transfer, or was
  collections only with `psi` kept and `mu = 2 psi + (retry_room ? 0 :
  1)` decreasing (`dretry`: not increasing), or executed an instruction
  and strictly decreased `psi` (`theorem_cpu_step_bounded`).
* `cpu_run::run_inv(log, lf, tr, tm, nd, xf, m)`, the invariant of
  `run_loop`'s loop (Verus checks it at the head of every iteration):
  `lf` is the index of the last read that found no request (-1: none),
  every later read found a request, `tm` the machine the iteration of
  that read left (the run's first machine if none), `tr` the states at
  the iteration heads since (`tr[0] = tm.g`, last = the current state,
  consecutive ones an `advances` step), `nd` the `dretry` iterations among
  them, `xf` whether one ran a task transfer; unless `xf`:
  `instr_steps(tr) + psi(m) <= psi(tm)` and `|tr| - 1 + mu(m) <= mu(tm) +
  nd`. Since branch proofs/cpu-transfers also, with no condition,
  `run_inv_tasks(tr, tm, nd, m)` (opaque; the loop only passes it on):
  `instr_steps(tr) + gpsi(m) <= gpsi(tm)` and `|tr| - 1 + gmu(m) <=
  gmu(tm) + nd`, `gmu(m) = 2 * gpsi(m)` plus 1 while the machine lacks
  the room its instruction checks (`lemma_calm_gmu`: a calm iteration,
  task transfer included, strictly decreases `gpsi`, or only collected
  and grew the stack). `step.rs` is unchanged: `lemma_run_step` proves the
  new part.

The statements. `theorem_run_bounded`: `run_inv(log, lf, tr, tm, nd, xf,
m)` implies that every read after index `lf` found a request, that
`psi(tm) <= tm.frames * (4C + 3) + (C + 1) * tm.stack`, and, if `!xf`,
that the iterations since the one of read `lf` executed `instr_steps(tr)
<= psi(tm)` instructions (`cpu::instr_steps`: steps that are not
collections only) and number `|tr| - 1 <= 2 * psi(tm) + 1 + nd`. The
iteration of read `lf` executes at most one instruction after it (every
iteration executes at most one: `step_post`). `theorem_run_preempted`:
with in addition the hypothesis that every read at index `j` or later
found a request, `lf < j` and the same bounds: once the scheduler has
stored the marker, `run_loop` executes at most `psi(tm) + 1` bytecode
steps (`tm` at or before the store) before it returns, unless a task
transfer runs. Hypotheses, all about the C++ and stated, not proved:
(H-store) the scheduler stores `PREEMPTION_MARKER` into the word the core
reads (`Preemption::from_raw(c.watermark)`, `ffi.rs`), the store becomes
visible to the core's relaxed loads, and until the run returns no C++ code
(the scheduler, another thread, or a C++ function the core calls during
the run: a primitive, an allocation, a collection, stack growth) writes
any other value into the word. Since branch proofs/cpu-clear-discipline
(2026-12-03) that is all of it: the core's own clear is proved, not
assumed (`theorem_clear_discipline`, below: in a run the core clears the
word at most once, after the run's last read, which found a request, in
the iteration that leaves `run_loop` with `RESULT_PREEMPTED`; until then
H-store also had "the core clears it itself only right before it returns
`RESULT_PREEMPTED`", by inspection of its 11 calls of `Preemption::clear`,
which had no contract); (H-room, only for the iteration
count) `nd` stays 0: the collector keeps a call's room when it shrinks
the running task's stack (`Stack::shrink_v2_for_gc` keeps `2 *
max_height + RESERVED_STACK_FOR_CALLS + V2_FRAME_WORDS +
V2_STACK_RESERVE` free words above the frame records, more than
`retry_room` needs). Why a loop invariant: `run_loop` may run forever
(`exec_allows_no_decreases_clause`), so a bound on an execution that has
not returned is a property of each of its prefixes; Verus proves
`run_inv` at the head of every iteration, and the two theorems take it as
their premise. Also at each return (preempted, yielded, ended) the run's
last iteration started from a state with `run_inv`.

Without the transfer exception (branch proofs/cpu-transfers):
`theorem_run_bounded_tasks`: `run_inv(log, lf, tr, tm, nd, xf, m)`
implies that every read after index `lf` found a request,
`instr_steps(tr) <= gpsi(tm)`, `|tr| - 1 <= 2 * gpsi(tm) + 1 + nd` and
`gpsi(tm) <= tasks_bound(tm)` (above: `(12C + 10) * F + (C + 1) * W +
(8C + 7) * T` over the running task and the stack objects of `tm`'s
heap), for any `xf`. `theorem_run_preempted_tasks`: with in addition
every read at index `j` or later finding a request, `lf < j` and the
same bounds. Same hypotheses (H-store; H-room for the iteration count).
The bound is in terms of `tm` alone: tasks created after `tm` are paid by
the frame `core.task_new` returns from. It grows with the tasks in `tm`'s
heap; their number is limited by the process' heap quota (each task is a
stack object and a task instance), which is a C++ property (clause 10),
not part of this theorem.

What it does not say, by name. (1) Task transfers (`xf`): no longer an
exception since branch proofs/cpu-transfers (the `_tasks` theorems
above); the old theorems keep their `!xf` form. (2) Primitive
calls: the theorems count bytecode steps; a PRIMITIVE is one step and
makes one call of `toit_v2_primitive` (`primitive::gc_call_primitive`,
its only caller; by inspection), which runs the primitive's body up to 4
times (the first call and up to three retries, after two collections and
a failure report, `v2_primitive_failed`); its running time is the C++'s,
bounded only as listed above (input limits, the blit budget, the kill
after the run-time limit, tests). The other C++ calls of a step
(allocation, stack growth) collect at most twice per allocation before
they give up (`toit_v2_allocate_exception` makes two allocations)
(`interpreter_v2.cc`, the
`attempts < 4` loops; by inspection). (3) `dretry` iterations: counted, bounded only
under H-room.

Non-vacuity (temporary mutants, all failed as they must): `call_fast`
without "the fast path only when the read found no request" (the fast
pushes of `op_invoke_static`/`_virtual` fail `read_post`); the read
removed from the BRANCH_BACK arm of opcode 85 (with its `read_once`
clause and helper lemma also removed: `step_r`'s `rread_post` fails);
`calm` with "collections only" in place of `grew` (a retry without the
room flag: `lemma_calm_mu` fails); `grew` without `!retry_room(m0)`
(`lemma_calm_mu` fails); `theorem_run_bounded` with the bound `psi(tm) -
1`; `assert(false)` in `theorem_run_preempted`; `nonread_op` admitting
the calls (`lemma_nonread_outcome` fails).

**`theorem_checked_ops`, `theorem_run_checked_reads`**
(`verified/core/src/cpu_run.rs`, `step.rs`; branch
proofs/cpu-read-coverage, 2026-12-03; clause 8, roadmap 14c). Ghost code
only (two ghost variables and a lemma call per continuing arm of
`run_loop`; nothing at run time); no new trusted item, assume or axiom;
not an epoch input. Definitions: `checked_op(op)`: `op` is a lazy global
(LOAD_GLOBAL_VAR_LAZY, _WIDE), INVOKE_STATIC, INVOKE_BLOCK, TRY, a virtual
call or operator (INVOKE_VIRTUAL to INVOKE_SIZE, opcodes 58 to 80; the
unchecked twins INVOKE_VIRTUAL_GET_U/_SET_U by their base opcode), a tail
call (INVOKE_STATIC_TAIL, INVOKE_LAMBDA_TAIL, INVOKE_INITIALIZER_TAIL) or
a BRANCH_BACK opcode (BRANCH_BACK, BRANCH_BACK_IF_TRUE/_FALSE/_IF_NOT_NULL,
BRANCH_BACK_S): the complement of `nonread_op`. `checked_around(g0, ga,
gb, g1)`: `ran_around(g0, ga, gb, g1)` (collections, an outcome from `ga`
continuing in `gb`, collections), `checked_point(ga, gb)` and not
`transfer(ga)`. `run_reads(log, hm, hn, m)`, the second invariant of
`run_loop`'s loop next to `run_inv` (Verus checks it at the head of every
iteration): `hm` the machines at the heads of the run's iterations so far
(the last is the current machine `m`), `hn` the number of reads made
before each (`hn[0] = 0`, the last is `log.len()`), and for every
iteration `i`: `hn[i] <= hn[i + 1]`, `advances(hm[i].g, hm[i + 1].g)`,
and unless `grew(hm[i], hm[i + 1])` or `dretry(hm[i], hm[i + 1])`, every
`checked_around(hm[i].g, ga, gb, hm[i + 1].g)` has a read `log[k]`, `hn[i]
<= k < hn[i + 1]`, that found no request.
* `theorem_checked_ops`: if `accepts(p, c, trusted)`, `wf(p, c, s)`,
  `outcome(p, s, o)`, `continues(o, s2)`, `checked_point(p, s, s2)` and
  not `transfer(p, s)`, then `checked_op(cur_op(p, s))`. From
  `lemma_nonread_outcome` (per opcode family one `reveal(step)`;
  exhaustive by `sound_instr::lemma_families`).
* `theorem_run_checked_reads`: `run_reads(log, hm, hn, m)` implies the
  shape above and, for every iteration `i < |hm| - 1` and states `ga`,
  `gb` with `checked_around(hm[i].g, ga, gb, hm[i + 1].g)`, not
  `grew(hm[i], hm[i + 1])` and not `dretry(hm[i], hm[i + 1])`: some `k`
  with `hn[i] <= k < hn[i + 1]` and `!log[k]`. Proof: an iteration's
  `read_post` (from the dispatch's contract: `step_r`'s `rread_post` and
  `step_post` via `lemma_rread_next`, or `slow`'s `read_post` after a
  `Slow` result via `lemma_read_post_seq`) is a read that found no
  request or `calm`; `calm` is `grew`, `dretry`, an instruction that is
  not a `checked_op` (none of its transitions is a checked point but the
  transfer: `theorem_checked_ops`), or a transition that is no checked
  point between the iteration's own states (collections keep the frames
  and the bci, so the transition between the states around them is none
  either) (`lemma_iter_reads`); later reads only append
  (`lemma_iter_ok_ext`).
The exception for `grew`/`dretry` is needed and harmless: such an
iteration executes no instruction (the state is the one before, up to
collections), but the spec's relation cannot tell that from a transition
whose result equals a collection (a method whose first instruction is a
tail call to itself is one); it runs again in a later iteration, which
does read. Together with `theorem_run_bounded_tasks` (the same loop heads)
this states the CPU clause without reference to the handlers: the run's
checked points read the word, and between two reads that found no
request at most `gpsi` instructions execute. What stays outside: the
run loop of programs that were not accepted (`machine.rs`, unverified;
`requested_unlogged` has `requires false`); H-store and H-room
(above).

Non-vacuity (temporary mutants, all failed as they must; script
`opentoit-sandbox-artifacts/cpu-read-coverage/mutant.sh`): `checked_op`
without the BRANCH_BACK opcodes, or without the tail calls
(`theorem_checked_ops` fails); `iter_reads` without the `grew`/`dretry`
exception (`lemma_iter_reads` fails); the theorem's read at `hn[i] < k`
(fails); `lemma_iter_reads` without the opcode lemma (fails);
`run_loop`'s slow arm without its `run_reads` step (the loop invariant
fails); `calm` admitting every instruction that ran (`lemma_iter_reads`,
`lemma_calm_mu` fail); the tail-call read removed from
`tail::Machine::replace_finish` with its contract changed to "no read"
(the INVOKE_STATIC_TAIL handler's `read_post` fails).

**`theorem_clear_discipline`** (`verified/core/src/cpu_run.rs`, with
`view.rs` and the contracts of `step.rs` and the handlers; branch
proofs/cpu-clear-discipline, 2026-12-03; clause 8, the core's part of
H-store, roadmap 14c (vi)). Ghost code only: the device library's machine
code is unchanged (the disassembly of the core object is identical,
thumbv7m, both loop configurations); no new trusted item, assume or
axiom (the one external body is the store itself, `store_clear`, the old
`clear` made private and renamed); new verification epoch b66373fe
(view.rs is an input; was 701c2544). Definitions:
* `view::ReadLog` gains a private ghost flag, `cleared()`: `new` makes a
  log that is not cleared; nothing resets the flag. The reads
  (`Preemption::requested`, `word_read`) require a log that is not
  cleared and keep it so. `Preemption::clear(log)` requires a log that is
  not cleared whose last read found a request, leaves the reads as they
  are and sets the flag; the store it makes is private (`store_clear`),
  and `clear_unlogged` (for the unverified loop of programs that were not
  accepted, `machine.rs`) has `requires false`. So in a run, whose log
  `run_loop` makes, no read follows the clear and there is at most one
  clear, right after a read that found a request.
* `step::clear_post(l0, l1, r)`: if `l1` is cleared, `r` is
  `Exit(RESULT_PREEMPTED, 0)`, `l1` has more reads than `l0` and its last
  found a request. Every function that takes the log (31: the reading
  handlers, `push_call`, `replace_finish`, `op_try`, `step_machine`,
  `slow`, `step_r`, `step_c`, `step_cold`, ...) requires it not cleared and
  states `clear_post` (`call_fast` states that it does not clear).
* `run_loop` keeps `!log.cleared()` as a loop invariant (Verus checks it
  at the head of every iteration: an iteration that continues has not
  cleared), and leaves only through `leave_exit`, which requires
  `step::exit_clear(log, state)` (if cleared: `state ==
  RESULT_PREEMPTED`, and the last read found a request), and
  `leave_stuck`, which requires the log not cleared (the exit before the
  first instruction asserts `exit_clear`).
* `theorem_clear_discipline(l0, l1, c)`: if `!l0.cleared()` and
  `clear_post(l0, l1, c)` (an iteration of `run_loop` as the dispatch's
  contracts state it), then `c` is `Next` or `Slow` only with `l1` not
  cleared, and if `l1` is cleared, `c` is `Exit(RESULT_PREEMPTED, 0)`, the
  iteration read the word and its last read, the run's last, found a
  request.
Consequence for H-store: the reads of a run all come before the core's
clear, so a read at index `j` or later can miss a stored request only if
C++ code wrote the word (the narrowed H-store above).

Non-vacuity (temporary mutants, all failed as they must; script
`opentoit-sandbox-artifacts/cpu-read-coverage/mutant.sh`): a clear on
`unwind::op_try`'s path where the read found no request (`clear`'s
precondition and `op_try`'s `clear_post` fail); `call_fast` clearing on a
request before going to the slow path (its post fails); a read right after
the clear in `replace_finish` (`requested`'s precondition and
`replace_finish`'s post fail); `run_loop`'s invariant without
`!log.cleared()` (`step_r`'s precondition fails); `clear_post` without
`r == Exit(RESULT_PREEMPTED, 0)` (the loop invariant and the
preconditions of `slow` and `leave_exit` fail); `step_c` without `clear_post`
(split loop: `step_cold`'s post and `slow`'s precondition fail).

**Mailbox jobs** (`verified/cxx/harness/mailbox_quota_step.cc`,
`mailbox_quota_run.cc`, `mailbox_quota.h`; run.sh jobs
`mailbox-quota-step-append`, `mailbox-quota-step-notify`,
`mailbox-quota-step-remove`, `mailbox-quota-notice`, `mailbox-quota-run`;
branch proofs/resource-bounds, 2026-11-30, the inductive step split by
operation on branch fix/mailbox-step-split; clause 9). The
configurations as `run.sh --list` gives them, with their tier
(`verified/cxx/annotated/model-check-jobs.sh`; the gate runs the fast tier
only); each passed on the code of branch fix/hardening-dec26 with its
aggregate bound (5ee007648) and the split harness (kept logs:
opentoit-sandbox-artifacts/fix-hardening-dec26/logs/r5-*): fast,
`mailbox-quota-step-append/ILP32`, `/ILP32-abi`, `/ILP32-esp32`,
`mailbox-quota-step-notify/ILP32`, `/ILP32-abi`, `/ILP32-esp32`,
`mailbox-quota-step-remove/LP64`, `/ILP32`, `/ILP32-abi`,
`/ILP32-esp32`, `mailbox-quota-notice/LP64`, `/ILP32`, `/ILP32-abi`,
`/ILP32-esp32`, `mailbox-quota-run/ILP32`, `/ILP32-abi`,
`/ILP32-esp32`; slow, `mailbox-quota-step-append/LP64`,
`mailbox-quota-step-notify/LP64`, `mailbox-quota-run/LP64`.
The invariant of a receiver's mailbox, over the real `src/process.cc`:
(a) `mailbox_count_`/`mailbox_bytes_` are the number and the summed sizes
of the queued system messages, the receiver's share list `shares_` has
one node per restricted sender group with queued messages (distinct
gids, count > 0) holding the number and summed sizes of that group's
queued messages, `restricted_count_`/`restricted_bytes_` those of all
restricted messages, and every queued system message has a nonnegative
size; (b) each share is within the group's quotas qc, qb and, where the
receiver's quota is positive, within that quota; (b') where the
receiver's `max_mailbox_messages` `Q` is positive and `Q * 3`
representable, `restricted_count_ <= Q * 3`, and where
`max_mailbox_bytes` `B` is positive and `B * 3` representable,
`restricted_bytes_ <= B * 3`; (c) when the receiver's `max_mailbox_messages`
`Q` is positive and `Q * 4 + 8` representable, `mailbox_count_ <= Q * 4 +
8`, and when `max_mailbox_bytes` `B` is positive and `B * 4 + 8 * 48`
representable, `mailbox_bytes_ <= B * 4 + 8 * RPC_ERROR_REPLY_MAX_SIZE`.
A message's size is what `process_send` sets: the encoded size and the
out-of-line data plus `SYSTEM_MESSAGE_OVERHEAD` (src/messaging.h; the
`SystemMessage`, its header and two heap block headers: 64 bytes on
32-bit targets, 120 on 64-bit hosts); the jobs take sizes symbolic.
* Base case (`mailbox-quota-run`): a new process' counters are 0 and its
  FIFO empty, and after each of two symbolic operations from there
  (enough to create a share and then either extend or free it; the
  inductive step covers longer sequences from any state that satisfies
  the invariant) the invariant holds, the counters checked against every
  queued message. A share created again after it was freed is not
  covered by this job; `mailbox-sender-budget-again` checks it (concrete
  operations, symbolic sizes and quotas: a group's message after its
  share was freed is admitted against a new share, which is freed in
  turn; `--memory-leak-check`; `/LP64`, `/ILP32` and `/ILP32-esp32`, fast,
  each passed: opentoit-sandbox-artifacts/fix-hardening-dec26/logs/
  r6-runsh-sender-budget-again-alone.log). That admission starts from the state the
  job's earlier claim pins down after the drain (no shares, restricted
  totals 0, empty FIFOs), so it repeats a first admission: no mutant was
  found that its own claim alone catches
  (`mailbox-sender-budget-again-kept-share` is caught by the drain's claim
  first). A job with three operations, `mailbox-quota-run3` (slow tier,
  no mutant of its own: `mutation-coverage.txt`), passed at
  `mailbox-quota-run3/ILP32` and `/ILP32-esp32` (fix-hardening-dec26/logs/
  r5-runsh-slow-run3-ilp32.log, r6-runsh-run3-ilp32-esp32-alone.log); `mailbox-quota-run3/LP64`
  has no verdict, and there is no `/ILP32-abi` job (`device-coverage.txt`:
  the two-operation base case and the inductive step run there, and
  together they cover every sequence, three operations included).
* Inductive step (`mailbox-quota-step-append`, `-notify`, `-remove`, one
  job per public operation, `CXXV_STEP_OPERATION` 0, 1, 2: the operation
  is the harness's only choice of it, made after every other input, and
  only the branch that runs it and the computation of the mailbox after
  read it, with the same partition (any other value runs as 2); so the
  three jobs, with the same assertions and unwinding bound, check exactly
  the paths of one job with a symbolic operation, which the harness still
  builds without the macro): from any mailbox satisfying the
  invariant (a head message and any number of messages after it, summed),
  each public operation keeps it: `Process::_append_message(SystemMessage*,
  reply_to)` (with its refusal paths: quotas, the group's share, the
  restricted total, the sandbox heap floor, the reply grant), `Process::_append_message(Message*)`
  and `Process::remove_first_message()`, with symbolic sizes, quotas,
  floor, receiver policy and grants. These are the only code that changes
  the counters or the FIFO. Hence (a) to (c) hold after every sequence of
  operations, of any length.
* The refused reply's error reply (`mailbox-quota-notice`): the same step
  for a reply to a sandbox (`queue_reply_notice_locked`: an error reply,
  or the sandbox ended, `lose_reply_locked`, exit 244).
* Hypotheses: (H1) every restricted message carries quotas `0 <
  restricted_max_count <= qc` and `0 < restricted_max_bytes <= qb`
  (process_send sets them from the sender's policy: positive for the
  untrusted defaults; a launcher's quota 0, "unlimited", voids (b)); (H2,
  notice job only) `MessageEncoder::encode_rpc_error_reply` returns null
  or an encoding of at most `RPC_ERROR_REPLY_MAX_SIZE` bytes and
  `decode_rpc_reply_id` a nonnegative id or failure (their bodies are
  replaced by these contracts in that job: ESBMC does not run the
  encoder's delegating constructors; messaging.cc asserts the size in
  debug builds). No hypothesis on the counters: `queue_reply_notice_locked`
  ends the sandbox rather than add an error reply whose counters would not
  be representable (an unlimited quota, 0, at `INTPTR_MAX`; section 7,
  item 13, found by this job when it still assumed the mailbox far from
  `INTPTR_MAX`, its former H3). (H3) the jobs model two restricted
  sender groups (gids 1 and 2): the share list is checked with up to two
  shares, in both orders; that a third group behaves like the second is
  argued, not checked (a share passed over twice by `find_share_locked`
  before the one it looks for, a share unlinked from between two others:
  the same statements the two-share lists run). In the inductive step
  the messages behind the head may also come from any number of further
  groups: they count in the restricted total, and their shares are left
  out of the list (the operations on gid 1 and 2 only walk past such
  shares, and never remove them: they are not the head). Hence the
  aggregate bound (b') is checked in the inductive step only: in the base
  case the two groups' shares, each within the receiver's quota, total
  at most twice it, so (b') holds there whatever the code's aggregate
  check does (`mutation-coverage.txt` lists that property of
  `mailbox_quota_run` without a mutant for this reason). (H4) none for
  the share's allocation: `mailbox-delivery` replaces the VM's nothrow
  allocation of a share by one that fails nondeterministically and checks
  that the message is then refused before anything changes
  (`Process::append_system_message_locked`); the other mailbox jobs take
  ESBMC's nothrow `new`, which never fails. The locking (one mutex around
  each operation) is the subject of `mailbox-delivery` and
  `mailbox-removal`, not repeated here.
* Mutants: a restricted group admitted one message beyond its share
  (`mailbox-quota-restricted-room`), a share not capped by the receiver's
  quota (`mailbox-quota-share-receiver-cap`,
  `mailbox-delivery-share-receiver-cap`), a removal that does not refund
  the share (`mailbox-quota-refund`, `mailbox-quota-run-refund`), a
  delivery that does not charge it (`mailbox-delivery-restricted-uncharged`);
  the restricted total bounded by 4 instead of 3 times the receiver's
  quota (`mailbox-quota-aggregate-factor`), its bytes not bounded
  (`mailbox-delivery-aggregate-bytes`), not refunded
  (`mailbox-quota-run-aggregate-unrefunded`); a failed share allocation
  that admits the message (`mailbox-delivery-share-oom-admitted`), a share
  allocated for every message, not only a group's first
  (`mailbox-delivery-share-every-message`); a system message without a
  reply grant queued without its admission
  (`mailbox-quota-step-notify-unadmitted`, which only the operation
  -notify reaches); `mailbox-sender-budget`: a share shared between groups
  (`-shared`), not charged (`-uncharged`), not refunded (`-unrefunded`),
  not freed (`-leak`), kept after its group's last message
  (`mailbox-sender-budget-again-kept-share`); each killed at both word
  sizes. Each step mutant runs in the job of the operation that reaches
  its mutation (the admission's to -append, `mailbox-quota-refund` to
  -remove).
* Scope: per (sender group, receiver) pair, inside the receiver's own
  bound, and at a receiver with quotas all groups together within three
  quarters of it (docs/sandbox-policy.md, "Mailbox shares", which states
  the total bound for N containers and what a hostile sandbox can still
  do) (the number of groups counts exited groups whose messages are still
  queued).

**Heap jobs** (`verified/cxx/harness/heap_quota.h`, `heap_quota_step.cc`,
`heap_quota_run.cc`; run.sh jobs `heap-quota-grow`, `-external`,
`-refund`, `-limit`, `-receive-admitted`, `-run`, `-floor-grow`,
`-floor-external`, and the negative job `heap-quota-slack`, each LP64 and
ILP32 with the hosts' 32 KB pages and, since branch
fix/receive-quota-ilp32 (2026-12-02), ILP32-4k: 32-bit words with the
devices' 4 KB pages (the 32-bit host configuration TOIT_HOST_SMALL_PAGES;
before, no job had 4 KB pages, although the slack below was stated for
them); the two floor jobs also as ILP32-esp32, in the ESP32 configuration
(since branch audit/device-config-coverage, 2026-12-02: the devices'
TOIT_ESP32, TOIT_FREERTOS and TOIT_EMBEDDED branches of these files as an
ESP32 build takes them (src/top.h defines TOIT_EMBEDDED with TOIT_FREERTOS or
TOIT_ZEPHYR, upstream #3322; the TOIT_EMBEDDED branches of the floor settings,
0 on devices other than the ESP32, are not compiled in these jobs), the floor
and the growth headroom from Kconfig, every value of their range 0 to 1024 KB
(hypothesis H-KCFG), the free system heap from `heap_caps_get_free_size`,
any value at each call (H-CAPS), no simulated system heap; the property
per step: each page and each external buffer leaves the floor plus the
growth headroom free in the free system heap the VM read for it; before,
the floor was proved for the hosts' -X flags and simulated system heap
only, and for the devices it was not established);
branch proofs/heap-accounting, 2026-11-30; clause 10; the negative
job `heap-quota-receive`, the finding of section 7 item 14, is gone since
its fix, branch fix/receive-quota, 2026-12-01). The counters of a process heap (the default
generational heap; the proved collector's configuration TOIT_SANDBOX_RUST_GC since branch proofs/heap-bound, below; the host prototypes behind
TOIT_SANDBOX_GC_PROTOTYPES, an option until 2026-12-26, were not covered): `O`
and `N` the bytes of the old and new space's chunks (`Space::size`), `E`
= `external_memory_`, `L` = `limit_`, `P` = `pending_limit_`, `M` =
`max_heap_size_` (installed by the `Process` constructor from the policy;
`set_max_heap_size` is denied to sandboxes). The invariant, for `M > 0`:
(A) `E` is the sum of the accounting sizes of the live registrations (the
external byte arrays and strings with an active VM finalizer: a byte
array's length, a string's length + 1; an AllocationManager's buffer
until it is kept); (B) `P <= M` and `L <= M`; (C)
`O + N + E <= max(M, TOIT_PAGE_SIZE)`, so `reserved_heap_bytes()`
never saturates; (D) `O` and `N` are page multiples.
* The exact slack is `max(0, 1 page - M)`: the initial page of a heap
  whose quota is below one page (32 KB on hosts, LP64 and ILP32 jobs; 4 KB
  on devices, ILP32-4k jobs; the defaults are
  64 MB and 128 KB); a heap with `M >= 1 page` has none: `O + N + E <= M`.
  Until 2026-12-01 (branch fix/receive-quota, section 7 item 15) it was
  `max(0, 2 pages - M)` with `L <= max(M, 2 pages)`: the `ObjectHeap`
  constructor computed its first limit (`L = 2 pages`) before the `Process`
  constructor installed `M`, in force until the first primitive returned
  or the first collection; the `Process` constructor now installs the
  capped limit (`L = P`) right after `M`.
  `heap-quota-slack` shows the slack is needed (with the bound `M` the base
  case fails). Outside the counters and so outside the bound: the
  collector's per-heap spare page (one page, taken by a scavenge when
  `large_heap_heuristics() > 60`, the host default), chunk descriptors,
  page metadata and the VM finalizer nodes of external objects (malloc;
  the callable nodes are charged since branch proofs/uncharged-memory,
  NODE below).
* Base case (`heap-quota-run`): the real `Process`, `ObjectHeap` and
  `TwoSpaceHeap` constructors on an initial page give `O = 0`, `N = 1
  page`, `E = 0`, `L = P = min(M, 4 pages)`; then two
  symbolic operations, the external counter checked against the list of
  registrations made (not a summary).
* Inductive step, from any state satisfying (A) to (D), with symbolic
  counters, limits, quota, floor settings and policy kind: GROW
  (`TwoSpaceHeap::allocate`, the one way every `ObjectHeap` allocator
  reaches the heap, its retry path into the old space, and a scavenge's
  promotion `OldSpace::allocate`; the old space grows only in
  `allocate_in_new_chunk` within `TwoSpaceHeap::max_external_allocation`);
  EXTERNAL (`Process::allocate_byte_array` and `allocate_string`, external:
  AllocationManager's admission, charge and refund on failure, the header
  allocation, which may itself grow the old space, and the VM finalizer);
  REFUND (`VmFinalizerNode::free_external_memory`: a dead registration,
  also the heap's teardown through `heap_dying`; `ByteArray::neuter`:
  process_send's transfer); LIMIT (`leave_primitive`, `update_pending_limit`,
  `ObjectHeap::gc` with the collector by its contract H-GC); RECEIVE
  (`MessageDecoder::register_external_allocations`, the receipt of a
  message's out-of-line blocks, through `Process::adopt_external_allocations`:
  with a quota, admitted as one external allocation; the step also checks
  that a message refused for good, `EXTERNALS_NEVER_FIT`, could never fit:
  its blocks exceed the quota less the heap's page); NODE (since branch
  proofs/uncharged-memory: a callable finalizer node, `add_finalizer`'s
  Toit finalizers and weak maps, through
  `ObjectHeap::prepend_callable_finalizer`: admitted by
  `admit_callable_finalizer_node` as `AllocationManager` admits a buffer,
  the quota and the floor, then charged `CALLABLE_FINALIZER_NODE_BYTES`, 32
  on 32-bit targets, by the node's constructor `CallableFinalizerNode::
  charge`; and the deletion of a live node, refunded by its destructor,
  which every deletion runs: removal, delivery, the collector's passes, the
  heap's teardown; `heap-quota-node`, with the collection's passes in
  `heap-quota-gc-*`, S6).
* The floor (`heap-quota-floor-grow`, `-floor-external`, `-floor-node`):
  for a sandbox with a floor, a GROW, EXTERNAL or NODE operation that takes
  system memory (pages, an external buffer or a node) succeeds only if the
  free system heap (`Process::system_free_bytes` as `sandbox_heap_room`
  measures it; on hosts the simulated system heap) was at least the floor
  plus the growth headroom plus what it took. The three sites are
  `OldSpace::allocate_in_new_chunk` (through
  `TwoSpaceHeap::max_external_allocation`), `AllocationManager::alloc` and
  `ObjectHeap::admit_callable_finalizer_node` (`sandbox_floor_allows`; also
  in the ESP32 configuration, ILP32-esp32, where the job observes the
  node's `new (std::nothrow)` as it observes `malloc`). These jobs are of
  the default options (1.5). With TOIT_SANDBOX_RUST_GC a heap in the
  copying mode takes its pages in `TwoSpaceHeap::copying_allocate_slow`
  instead of the first site, after the same `max_external_allocation`; no
  `heap-quota-floor-*` job runs that site (review), and
  `heap-quota-rust-*` checks the quota there, not the floor. In a VM built with
  TOIT_SANDBOX_RUST_GC_GEN (hosts) a fourth: a minor collection's spare
  pages (`SandboxRustCollector::collect_minor`, min(2 nf, 64) pages, admitted
  together by `TwoSpaceHeap::max_external_allocation` before any is taken;
  reviewed, no model-checker job since the `gen-glue-*` jobs were removed
  on 2026-12-26, not by a
  `heap-quota-floor-*` job). The other sites that take system
  memory for a sandbox are not covered (the gap for the VM-wide floor);
  the inventory of branch proofs/uncharged-memory (every allocation that
  code a sandboxed program reaches makes outside its quota; bytes on a
  classic ESP32: the size of the struct, ILP32 with the device's layout,
  rounded up to 8, plus cmpctmalloc's 8-byte header):

| Site | Bytes per unit (device) | Count for one sandbox | Charged | Floor | Released | Class |
|---|---|---|---|---|---|---|
| `Process` (with its `ObjectHeap`), `ProcessGroup`, its grant array, the termination message | 536, 72, at most 264, about 60 | one each (`max_processes` 1, `spawn` denied) | no | `sandbox_start_check` before the start (the start mark) | at exit | (a) about 0.9 KB |
| initial page and its chunk descriptor | 4096 + 40 | one | the page, in N (slack `max(0, 1 page - M)`) | start check | at exit | (a) |
| per-heap spare page (hosts, `large_heap_heuristics() > 60`; devices: one VM-wide page) | 4096 + 40 | one per heap on hosts, none on devices | no | no | at exit | (a) one page |
| chunk descriptors (`_new Chunk`) | 40 per page | the pages, at most `M / 4096` + 2 | no | no (the page is checked) | with the page | (b) 1% of M (1.3 KB at 128 KB) |
| GC metadata | 0: one block for the whole heap range at boot | none | - | - | - | (a) none |
| callable finalizer nodes (`add_finalizer`: `ToitFinalizerNode`, `WeakMapFinalizerNode`, 20 bytes) | 32 | was: none (a dead key's node holds no heap memory; it waits for the program's finalizer task); now `M / 32` | **yes, since proofs/uncharged-memory** | yes | its deletion (removal, the finalizer delivered, a dead weak map, exit) | was (c), now charged |
| VM finalizer nodes of external byte arrays and strings (`VmFinalizerNode`, 16 bytes) | 24 | one per live external object (and a neutered one until the next collection): own ones above 4000 bytes, received blocks above 128 bytes | no | no | the next collection that examines the key after it died (for an old key a full one); exit. By review and the collector's tests: that a dead key is always found is not proved (verified/gc/TRUSTED.md section 6); the bound does not need it, the bytes of a key not found dead stay charged | (b) at most 24 per 145 charged bytes (a received block of 129 bytes and its 16-byte header): 17% of M (5.3 KB at 32 KB, 22 KB at 128 KB) |
| timers (`timer.create`, `Timer`, 48 bytes) | 56 | `max_timers` 64 | no | no | `timer.delete`, exit | (a) 3.5 KB |
| timer resource groups (`timer.init`, 24 bytes) | 32 | 64 (`MAX_RESTRICTED_RESOURCE_GROUPS`) | no | no | exit | (a) 2 KB |
| monitor notifiers and their preallocated messages (`events.register_monitor_notifier`, 20 + 16 bytes) | 56 | one per resource: at most 64 (timers) | no | no | unregister, the resource's deletion, exit | (a) 3.5 KB |
| messages it sends (`process_send`: buffer at most `max_message_bytes`, `SystemMessage` 40 bytes on 32-bit targets) | the buffer (its 8-byte header included, rounded up to 8) + 56, and each out-of-line block + 8 | per sender group and receiver, `max_mailbox_messages` and `max_mailbox_bytes` (devices: 64, 16 KB; hosts: 256, 1 MB); at a receiver with mailbox quotas all groups together at most 3 x its quotas | the receiver's mailbox quota, the group's share | yes, at delivery (`message_floor_allows_locked`, clause 9) | consumed, the receiver's exit | (a) by the mailbox quota: the byte count includes `SYSTEM_MESSAGE_OVERHEAD` (64 bytes on 32-bit targets: the struct, the 8-byte header and two block headers), so only the buffer's rounding (at most 7 bytes) and the out-of-line blocks' table entries and block headers (16 bytes each, at most 8 per message) are beyond it |
| messages queued for it (replies, notices) | as above | its mailbox: 4 x the quotas, 8 reply notices | its mailbox quota | yes | consumed, exit | (a) |
| transient buffers: `float_parse`'s copy of a substring | the substring's length + 1, up to about M | one, during the primitive | no | no | before the primitive returns | (b) factor 1, transient |
| transient buffers: `float_to_string` (at most 378), `encode_error` (2 KB), `process_send`'s buffer before delivery (at most 8 KB), FreeRTOS's page probing (`allocate_chunk`'s rejected pages, `take_spare_chunk`'s candidate) | at most 8 KB (probing: pages it frees right away) | one, during the call | no | no | before the call returns | (a), transient |
| stacks, tasks, proxies, instances | heap objects | - | yes (the heap) | yes | - | - |
| spare pages of a minor collection (hosts, TOIT_SANDBOX_RUST_GC_GEN) | 32 KB + the chunk descriptor | min(2 nf, 64) per minor collection, `nf` the young pages (at most 32), admitted together against the quota's and the floor's room (`TwoSpaceHeap::max_external_allocation`) before any is taken | not while held (not on the page list during the call); a used one joins the page list and is counted from then on | yes, by the same admission (reviewed; no job) | at the end of the collection (unused ones freed; all freed on the fallback to a full collection) | (a), transient |
| the proved collector's tables (`TwoSpaceHeap::rust_gc_tables_`, malloc) | 5 words per page, 2 per root, 6 per node and 2 per VM node | one set per heap, sized by the last collection's table (with TOIT_SANDBOX_RUST_GC_SWEEP, hosts: one more word per page and 768 words for the FreeRuns; with _GEN, hosts: a minor collection's tables in the same buffer, and besides it the old-page records, two words per old page, and 768 words for the FreeRuns; when a page is added the buffer is grown, if smaller, to the next collection's size plus 256 words, `RUST_GC_TABLE_SLACK`, 64 words before 2026-12-26) | no | no | at exit (shrunk by the table policy) | (b) about 0.12 % of the heap's pages' bytes on 64-bit hosts (5 words per 32 KB page), plus roots and nodes |

  So, besides its quota, one sandbox holds at most (device, default
  policy): about 1 KB of start structures (start-checked), one page on
  hosts, 1% of M of chunk descriptors, 9 KB of timers, groups and
  notifiers, up to 17% of M of VM finalizer nodes (only when it receives
  many blocks just above 128 bytes): about 16 KB for M = 32 KB, about 33
  KB for M = 128 KB; and, transiently, a copy of up to M bytes in
  `float_parse` (the messages' memory is the mailbox quota's and
  floor-checked).
  Before the callable nodes were charged it was unbounded: a program that
  registers a finalizer on an object and drops it, without yielding, holds
  a 32-byte node per call and no heap memory (tests/sandbox/
  finalizer-node-quota-test.toit: on the 32-bit host build with 4 KB
  pages, 300,000 nodes and 8.8 MB of peak resident set against a 32 KB
  quota; now 896 nodes, then `MALLOC_FAILED`; section 7, item 17).
  Proposed, not done: the VM nodes charged as the callable ones (the
  EXTERNAL and RECEIVE admissions include the node: the decoder's
  admission of a receipt, `adopt_external_allocations`, and its VeriFast
  rendering change); `float_parse`'s copy through `AllocationManager`
  (its rendering then needs the manager's contract); the floor checked at
  `timer.init`, `timer.create` and `register_monitor_notifier` (their
  ESBMC `oom_clean` harnesses take the new failure path); the chunk
  descriptor in the page's floor check.
* Hypotheses: (H-GC, the default build's generational collector only;
  narrowed by branch proofs/heap-bound) `TwoSpaceHeap::collect_new_space`
  changes the counters only by these steps: (i) the new space ends with
  one page, the to-space page swapped in for the from-space page
  (`swap_semi_spaces`; proved of the swap in isolation by
  `gc-spare-exchange`, and that the spare is one page by
  `gc-spare-lifecycle` and `gc-spare-selection`); (ii) the old space
  gets pages only by promotion through `OldSpace::allocate`, each the GROW
  step this family proves from any state; (iii) it releases only whole
  old-space chunks (the sweep, `gc-sweep-chunk`: an empty chunk unlinked,
  then freed; the compaction's `mark_chunk_ends_free`), which lowers `O` by
  page multiples; (iv) it refunds external memory only by ending a
  registration, through `VmFinalizerNode::free_external_memory` (the
  REFUND step; that the key is dead is memory safety, `gc-external-finalizer`,
  not accounting); (v) it may take the per-heap spare page, outside the
  counters. That these are its ONLY changes of the counters is checked
  since branch proofs/h-gc-default, in two parts. (a) The access check
  (`verified/cxx/annotated/counter-access-check.sh`, check.sh section
  `counter-access`, with a self-test): from Clang's AST of every unit of
  the VM, with the host's flags and again with the esp32 firmware's, and
  (since branch proofs/review-mainline) both again with the proved
  collector (CMake TOIT_SANDBOX_RUST_GC on the host; the firmware with
  Kconfig TOIT_SANDBOX_RUST_GC, with and without
  TOIT_SANDBOX_RUST_GC_ALL; the H-GC-R configuration below), the
  counters' fields (`ObjectHeap::limit_`, `pending_limit_`,
  `max_heap_size_`, `external_memory_`, `Space::chunk_list_`, a chunk's
  bounds) are written only by the 17 functions of
  `counter-access.txt` (15 in the default build), no chunk is linked or unlinked outside the list
  primitives, and those functions and the ones between them and the
  steps are called only from the functions it lists, each with its step
  or why it is outside the sandbox (trusted-only modules). So a
  collection reaches a counter write only through the collector's own
  driver (`swap_semi_spaces`' `remove_chunk`/`take_survivors`,
  `sweep_heap`'s `OldSpace::sweep`, `compact_heap`'s
  `mark_chunk_ends_free`, the to-space's `SemiSpace` constructor and
  destructor, `ObjectHeap::gc`'s limits), GROW (`OldSpace::
  allocate_in_new_chunk`, called only by `OldSpace::allocate`) and REFUND
  (`Process::unregister_external_allocation`, called only by
  `VmFinalizerNode::free_external_memory`, the collector's finalizers, and
  by the other refund steps the heap jobs prove from any state or
  trusted-only primitives). (b) The collection jobs
  (ESBMC, harness `verified/cxx/harness/heap_quota_gc.cc`,
  `mc-mutants/heap-quota-gc.sh`): the REAL driver of `two_space_heap.cc`
  (`collect_new_space`, `do_scavenge`, `scavenge_root`/
  `clone_into_space`, `swap_semi_spaces`, `collect_old_space_if_needed`,
  `collect_old_space`, `perform_garbage_collection`, `sweep_heap`,
  `compact_heap`), `ObjectHeap::gc` with its limits, the real chunk
  lists (`Space::size`, `append`, `remove_chunk`, `take_survivors`, the
  `SemiSpace` constructor and destructor), `take_spare_chunk`,
  `free_chunk` and `mark_chunk_ends_free`, from ANY state satisfying the
  invariant: the new space ends with exactly one page, the to-space's;
  the heap holds no page outside its spaces but the spare (every live
  chunk is on a space or is the per-heap or VM-wide spare page, one page
  each); `O` changes by exactly the chunks GROW installs less the whole
  chunks released, `E` by exactly the refunds of dead registrations; a
  collection that freed pages reports an old-space collection; the
  invariant holds after `ObjectHeap::gc`. The failure paths are among the
  choices: a page that can't be had (the per-heap spare page, the
  devices' candidate), a promotion that fails (no room, no page, a
  failure from before: the object goes to the to-space and an old-space
  collection follows), an empty new space. Families `heap-quota-gc-old`
  (`collect_old_space` alone: two old chunks, one registration),
  `-old-grow` (one old chunk and a GROW step during the marking),
  `-scavenge` (`ObjectHeap::gc`: one new-space object reached from one
  root slot, one old chunk, one registration; the old-space collection by
  the contract the old families prove), each LP64, ILP32 and ILP32-4k,
  and `-freertos` (the scavenge with `TOIT_FREERTOS`: the devices'
  `take_spare_chunk`, ILP32); a mutant per property group. The inner loops
  are stubs whose contracts come from (a) and the jobs that prove them:
  GROW by `heap-quota-grow` (a failure changes no counter, a success
  installs whole pages within the invariant), REFUND by
  `heap-quota-refund`, the sweep by `gc-sweep-chunk` (each chunk kept, or
  unlinked and freed whole), the compaction's tops by the
  `gc-compaction-*` jobs, the marking, drains and pointer fixing write no
  counter (a); at most one GROW step from the inner loops and one refund
  per registration in a collection (bounds). What stays a hypothesis
  (H-GC, residual): the collector's memory safety as a whole, i.e. that
  it writes no counter field, chunk list link or chunk descriptor other
  than through those names (no store through a stray, dangling or forged
  pointer, no `memcpy` of an object over a heap structure: what (a) can't
  see), calls no counter writer through a function pointer, and refunds a
  registration only while it is live and once (the finalizer lists'
  integrity; `gc-external-finalizer` covers the key's death); and the
  heaps beyond the jobs' bounds, where the composition is argued (every
  step is proved from any state). Its to-space is the spare page,
  not charged to the quota (outside the bound, above). (H-GC-R, the
  TOIT_SANDBOX_RUST_GC configuration's collection, `heap_quota_rust`:
  `TwoSpaceHeap::collect` keeps a non-empty subset of the copying space's
  pages and refunds external memory only by ending
  registrations, by the
  sizes `rust_gc_fill_nodes` read before the call (the FREE verdicts of
  `rust_gc_apply_verdicts`); a collection whose tables can't be had is
  skipped and changes nothing. In a VM built with TOIT_SANDBOX_RUST_GC_GEN
  (hosts) a minor collection keeps the old pages and may add spare pages it
  admitted before the call (section 2.8): H-GC-R does not describe that
  case, which is reviewed only): that the collection and the copying
  mode's growth are this configuration's only changes of the counters is
  the access check's (a), since branch proofs/review-mainline (before, a
  review: the check parsed no unit with TOIT_SANDBOX_RUST_GC): its
  configurations with the proved collector add the writers
  `TwoSpaceHeap::copying_allocate_slow` (GROW, called only by
  `allocate_new_space`: `heap-quota-rust-grow`, `heap-quota-rust-step`)
  and `SandboxRustCollector::collect` (the page-list rebuild, a heap
  without pages included, called only by `TwoSpaceHeap::collect`; not
  model-checked since its `gc-rebuild-*` jobs were removed on
  2026-12-26: reviewed), and the calls `ObjectHeap::gc` to
  `TwoSpaceHeap::collect` and, for a heap not in the copying mode (a
  trusted heap; on hosts with `TOIT_SANDBOX_GC` unset, every heap),
  `TwoSpaceHeap::collect` to the generational `collect_new_space`; that
  last dispatch is reviewed, not run by a job (the `heap-quota-gc-*`
  jobs prove `collect_new_space` as the default build calls it, without
  TOIT_SANDBOX_COPYING_HEAP); the page pool, the tables and the knobs
  write no counter field. The compacting collector itself is proved to add no
  page (`entry::collect_inplace` ensures `tn == 0 || 1 <= tn <= nf`, Verus,
  both widths, since branch proofs/heap-bound; it has no to-space); the
  sweeping entry keeps the table's pages (`entry::collect_sweep`: every
  page with its new top; the glue keeps a subset: `sandbox_gc_sweep_verdicts`;
  reviewed). The compacting collector (not the minor collection: section
  2.8, D3) is proved to
  give a FREE verdict only to a key with its finalizer bit set (`fin::fate`),
  the glue's verdict surgery is model-checked, bounded (since branch
  proofs/verdict-apply-main; ESBMC jobs `gc-nodes-array`, `gc-nodes`, `gc-nodes-wide`,
  `verified/cxx/harness/gc_nodes.cc`, LP64 and ILP32, a mutant per property
  group): for finalizer lists of up to 2 registered, 2 queued and 2 VM
  nodes `rust_gc_node_count_of`/`rust_gc_fill_nodes_of` hand over every node
  once, in list order, with its kind, key, lambda and the external memory
  and size read before the collection; for lists of up to 1/1/1 and 2/1/1
  nodes and any words the collector writes over the array (every verdict
  value; key and lambda words that are addresses) `rust_gc_apply_verdicts_of`
  gives each node exactly its own verdict (KEEP: in its list with the
  collector's key and lambda; QUEUE: a registered node moved behind the
  queue once, a queued one left in place; DELETE and FREE: unlinked and
  deleted exactly once; FREE: the external memory read before the
  collection freed once, no other free), a verdict a node's kind cannot get
  is fatal, no node of no list is touched, and the three lists stay
  well-formed (no cycle, no node in two lists, each tail its last node,
  each list exactly its kept nodes in order). The page half of the glue
  (`TwoSpaceHeap::collect` with `SandboxRustCollector::collect`, which the
  devices run) is NOT model-checked since 2026-12-26: the ESBMC jobs
  `gc-rebuild-empty`, `gc-rebuild` and `gc-rebuild-two` (harness
  `verified/cxx/harness/gc_rebuild.cc`, LP64, ILP32, the ESP32
  configuration and the devices' struct layout) that checked it for heaps
  of up to two pages were removed, and `SandboxRustCollector::collect` was
  rewritten in the same commit, so their earlier verdicts do not carry
  over. What it must do is the assumption `sandbox_gc_verdicts`
  (verified/CONTRACTS.toml): hand the collector every page once, in
  address order, with its own mark and line words, zeroed new tops and
  the root values in `iterate_roots`' order; afterwards write every root
  back, apply the verdicts once, keep exactly the first `tn` pages and,
  when `keep_spare_page` agrees, page `tn` as the spare page, write the
  sentinels, clear every page's mark bits, free every other page exactly
  once, and set the allocation window and the counters (`Space::size`
  between one page and the `nf` pages before). It rests on review;
  tested on hosts in the verify mode (`TOIT_SANDBOX_GC_VERIFY=1`,
  `verify_pages`: the kept pages tiled by objects up to their tops, every
  root and every reference slot of a kept object an object start on a
  kept page). UNPROVED (section 2.8, item U4); (H-ROOM, until 2026-12-26: a
  bound on the room the policy gave trusted heaps of the proved collector;
  `rust_gc_adjust_limit` adds no room since, so nothing is assumed); (H-RECV, until 2026-12-01: the receiver
  had room for the message's blocks; the code establishes it since branch
  fix/receive-quota, section 7 item 14); (H-CFG) the floor and the growth headroom sum to a word
  (configuration; `sandbox_heap_room` adds them unchecked, so 32-bit host
  flags above `INT32_MAX` together would overflow); (H-SIM, hosts only)
  the simulated system heap's counter is at most `INTPTR_MAX / 2`, and in
  the floor jobs the quota at most `INTPTR_MAX / 4` (the simulation's
  clamp, section 7 item 15);
  refunds and transfers are of live registrations (the induction
  hypothesis (A)). Replaced by contracts, outside the property:
  `Space::size` by ghost counters (the sum of the chunk sizes, VeriFast
  `heap-limits`), the page provider and installer
  (`OldSpace::allocate_and_use_chunk`: one chunk of the requested pages,
  `old-chunk-install`), `OldSpace::allocate` (its bump and free-list
  paths change no counter; a miss calls the real `allocate_in_new_chunk`,
  here a nondeterministic choice, and the retry after an installation
  fits the new window, `old-chunk-expansion`), the new space's bump
  allocation (`SemiSpace::allocate` and its constructor), the collector
  (H-GC), the metadata tables on a scratch card, and `memset` in the VM
  sources (an external buffer's clearing: nothing; ESBMC loses the
  provenance of the address read back from the header). Input-state
  constraints besides (A) to (D): the collection counts within their
  range (VeriFast `gc-count`), the lifetime totals (statistics) 0. The
  functions under test are the VM's own: `src/heap.cc`, `src/process.cc`,
  `src/process.h`, and, extracted by run.sh (`heap_quota_inc`),
  `TwoSpaceHeap::{TwoSpaceHeap, max_external_allocation, allocate,
  new_space_allocation_failure, record_direct_old_allocation}`,
  `OldSpace::allocate_in_new_chunk`, `promotion_chunk_size`,
  `ByteArray::neuter`, `VmFinalizerNode::free_external_memory`,
  `MessageDecoder::register_external_allocations` (and, in
  `src/process.cc`, `Process::adopt_external_allocations`).
* Mutants (each killed at both word sizes): an allocation admitted a page
  past the limit (`heap-quota-past-limit`) and an external allocation one
  byte past it (`heap-quota-external-past-limit`), a refund that leaves the
  counter (`heap-quota-refund-lost`), a pending limit not capped by the
  quota (`heap-quota-pending-cap`), a new process without the quota's
  pending limit (`heap-quota-run-pending`), a new process whose first limit
  stays the constructor's two pages (`heap-quota-run-first-limit`), the
  floor skipped at either
  site (`heap-quota-floor-grow-skipped`, `heap-quota-floor-external-skipped`),
  the receipt's admission taken out (`heap-quota-receive-unchecked`: the
  finding of section 7 item 14 again) and a message refused for good a page
  early (`heap-quota-receive-never-fit-early`). In the ESP32 configuration
  (ILP32-esp32, branch audit/device-config-coverage) the two floor
  mutants above and the device branches' own: the floor setting taken in
  bytes instead of KB (`heap-quota-floor-esp32-kconfig-unit`) and the
  growth headroom dropped (`heap-quota-floor-esp32-no-headroom`); for the
  mailbox, a device floor test that admits whatever the free heap
  (`mailbox-delivery-esp32-floor`).
* Tiers (model-check-jobs.sh; CPU seconds alone): fast: `-grow` ILP32
  (48), `-external` ILP32 (100), `-refund` (5 to 11), `-limit` (6 to
  25), `-floor-grow` LP64 (46), `-slack` ILP32 (84; 130 since
  branch fix/receive-quota) and the mutants
  but two (the receipt's two: 8 to 13); slow: `-grow` LP64 (482),
  `-external` LP64 (413), `-receive-admitted` (since branch
  fix/receive-quota, the real admission: 335 ILP32, 408 LP64, at load 31
  to 43; before, under H-RECV, 137 and 151), `-run` (178 ILP32, 835 LP64; since branch fix/receive-quota about 360 ILP32 and 2100 to 2550 LP64, timeout 3 h), `-floor-grow` ILP32 (355),
  `-floor-external` (200 ILP32, 954 LP64), `-slack` LP64 (253),
  `heap-quota-run-pending` and `heap-quota-run-first-limit` LP64 and
  `heap-quota-external-past-limit` LP64
  (379). The bound is checked as a sum in a wider type: its form as a
  chain of subtractions took Bitwuzla more than ten minutes per step.
* The device configuration (branch proofs/audit-leftovers): the invariant
  jobs whose code has the floor's device branches run in the ESP32
  configuration too (`heap-quota-grow`, `-external` fast, `-run` slow,
  `/ILP32-esp32`: the Kconfig floor settings, heap_caps's free size, no
  simulated system heap; hypotheses H-KCFG, H-CAPS for H-CFG and H-SIM),
  with the mutants `heap-quota-past-limit`, `-external-past-limit` and
  `-run-pending` there; before, their device branches were "reviewed"
  (the floor only refuses). So do the mailbox jobs
  (`mailbox-quota-step-append`, `-step-notify`, `-step-remove`, `-notice`,
  `-run`, `-run3` (slow tier), `mailbox-sender-budget` and
  `mailbox-sender-budget-again`; mutants `mailbox-quota-refund`,
  `-run-refund`, `-notice-allowance` and those of `mailbox-sender-budget`;
  `mailbox-sender-budget-again-kept-share` runs at LP64 and ILP32 only,
  `mutation-coverage.txt` says why) and the jobs of the scheduler, the mailbox removal,
  the monitors, the process epoch, `process-send-body` and
  `process-blob-allocation` (whose property now includes the device's
  floor refusal; mutant `process-blob-allocation-floor-ignored`).
* The failed allocation (branch proofs/heap-bound): a failed GROW (the
  mutator's `TwoSpaceHeap::allocate`) or EXTERNAL allocation leaves the
  counters as they were (property "a failed allocation leaves the counters
  as they were", in `heap-quota-grow` and `-external`; mutant
  `heap-quota-failed-external-charge`, a failed external allocation that
  keeps its charge): the core's `ffi::Allocator` contracts say a failed
  allocation leaves the heap view, which since this branch carries the
  counters.
* The proved collector's configuration (branch proofs/heap-bound; harness
  `verified/cxx/harness/heap_quota_rust.cc`, jobs `heap-quota-rust-grow`,
  `-external`, `-step`, each LP64, ILP32, ILP32-4k, ILP32-esp32 and, since branch
  proofs/heap-bound-device, ILP32-abi: the page pool's knob record has a 64-bit
  member, 8-aligned on the devices, measured by the layout probe in
  `src/rust_pool_knobs.h`, the declaration `sandbox_gc.cc` and the harness
  both include; on the EC618, which has no sandbox heap floor
  and does not configure TOIT_SANDBOX_RUST_GC, the floor's functions are
  reviewed entries of device-coverage.txt, as for the other heap jobs):
  TOIT_SANDBOX_RUST_GC with TOIT_SANDBOX_COPYING_HEAP, where the heap of an
  untrusted process is in the copying mode of `src/sandbox_gc.cc`. The
  invariant gains (E) `O = 0` and `N >= 1 page`. The inductive step, from
  any copying-mode state with (A) to (E) (symbolic counters, limits,
  quota, floor settings, policy kind, allocation window, reopenable tail,
  stress window, page budget, pool knobs): GROW is `TwoSpaceHeap::
  copying_allocate` (the bump, then `copying_allocate_slow`: the reopened
  tail, the stress window, or a new page from the system heap or, for a
  trusted heap, the page pool, only when `max_external_allocation` leaves
  a page; the proved collector's tables, malloc'ed, outside the counters),
  EXTERNAL the same allocators as the default build with the header from
  the copying space, `-step` the glue's variant of the refund
  (`VmFinalizerNode::external_memory`, `free_external_memory(memory,
  size)`), `ByteArray::neuter` and LIMIT (`ObjectHeap::gc`, the collection
  by H-GC-R, `rust_gc_adjust_limit` for trusted heaps, `L = M`); the failed
  allocation's property as above, and, since branch
  fix/copying-used-double-count, a refused GROW leaves the used bytes
  (`TwoSpaceHeap::new_space_used`, which the statistics read) as they were
  (property "a refused allocation leaves the used bytes as they were").
  RECEIVE runs in the default build only:
  its code under test has no branch on these options and reaches no
  allocation. The base case is the default build's (`heap-quota-run`:
  the constructors on the initial page; `enable_copying_gc` changes no
  counter), not run in this configuration. Hypotheses: H-GC-R, H-CFG,
  H-SIM (hosts) (H-ROOM not since 2026-12-26, above). Functions under test: the default
  build's, and, extracted by run.sh, `TwoSpaceHeap::{process,
  copying_cut_window, copying_allocate_slow, rust_gc_adjust_limit}` and the
  glue's refund. Mutants (each in LP64, ILP32, ILP32-4k and ILP32-esp32): a page taken
  whatever the room (`heap-quota-rust-room`), a page taken but not added to
  the space (`-page-unlisted`), a failed external allocation that keeps
  its charge (`-failed-external-charge`), the copying mode's allocation
  sent to the generational heap, whose old space then grows (`-old-space`),
  the glue's refund of a string a byte short (`-refund-short`), the finding
  of section 7 item 16 put back (`-size-wrap`), and, since branch
  fix/copying-used-double-count, a refused page whose current page's used
  bytes stay added to the closed pages' bytes (`-refused-used`: the
  statistics counted the page once more per refusal). (The mutant of a
  trusted heap's limit not capped by the quota, heap-quota-rust-trusted-limit,
  was removed on 2026-12-26 by ce4e03ced; the cap in
  `rust_gc_adjust_limit` is checked by the property "the limits stay within
  the quota" without a mutant of its own.) Tiers: GROW and
  `-step` fast (10 to 37 s); EXTERNAL slow (ILP32 337 s CPU alone); EXTERNAL
  at LP64 is a known no-verdict (no verdict in 3600 s CPU, Bitwuzla): its
  code is the default build's external allocation, verified at LP64 by
  `heap-quota-external`, with the copying header path, verified at LP64 by
  `-grow`; its two mutants are killed at LP64.

**The start mark** (`verified/cxx/harness/sandbox_start.cc`, job
`sandbox-start`, since 2026-12-03, branch proofs/audit-leftovers): the
real `Process::sandbox_start_check`, which `programs_registry.spawn` and
`snapshot.launch` call before they allocate anything for a sandboxed
container (a trusted one, whose policy description
`PrimitivePolicy::describes_untrusted` refuses, is not checked; the callers
are not part of the job). With floor, headroom and start the floor
settings in bytes (`sandbox_heap_floor`, `sandbox_growth_headroom`,
`sandbox_start_bytes`), free the free system heap the call read
(`system_free_bytes`) and delay the restart damper's delay for the program
at the time it read, as mathematical integers: (S1) the verdict is
ALLOWED exactly when floor = 0, or delay = 0 and free >= floor + headroom
+ start; (S2) DELAYED exactly when floor > 0 and delay > 0; (S3)
SHORT_OF_MEMORY exactly when floor > 0, delay = 0 and free is below that
sum; (S4) the call changes no state (the simulated count, the flags, the
damper) and releases the process mutex it takes; (S5) it reads the free
heap once with a floor, never without, and no arithmetic overflows.
"What the start takes" is the configured start bytes
(`CONFIG_TOIT_SANDBOX_START_KB`, `-Xsandbox_start_bytes`), not the
measured size of the initial page and the `Process` object: whether 16 KB
cover them is a configuration fact, not part of the property. Proved at
LP64, ILP32, ILP32-4k and ILP32-abi with the hosts' -X flags (any int)
and simulated system heap, and at ILP32-esp32 with the Kconfig values
(every value of their ranges) and `heap_caps_get_free_size`. Hypotheses:
H-KCFG and H-CAPS (ESP32 configuration), the simulated count >= 0
(hosts), H-TIME (the monotonic clock reads a value in [0, 2^62]) and a
damper holding one entry for the program (any slot, any streak up to
`MAX_STREAK`, an end time from that clock) or none. Mutants: the start
bytes not counted (`sandbox-start-no-start-bytes`) and the growth
headroom not counted (`sandbox-start-no-headroom`), each in all five
configurations; the damper ignored (`sandbox-start-no-damper`, LP64); the
mark in a word again (`sandbox-start-mark-overflow`, ILP32: the overflow
of section 7 item 15, fixed on this branch); the device's start setting
taken in bytes (`sandbox-start-esp32-kconfig-unit`). About 50 to 70 s per
configuration (fast tier).

### 1.3 What "confined" means today

What the theorem gives about what an untrusted program can reach:

* **Values and references.** Every value the program holds is a small
  integer or the id of an object of its own process' abstract heap
  (`good`); it cannot forge a reference, read or write outside an
  object's fields or elements, or jump outside its code. Everything it
  can name is its own state: its stack, its globals, its heap, the
  read-only program heap.
* **Read-only data.** Bytecode cannot write the program heap (the spec's
  stores fail on read-only objects; the core's verified writes require
  `!ro`), and since 2026-11-26 (branch prims/trust-round) neither can a
  primitive within its contract: `prim_heap_ok` keeps every read-only
  object unchanged and every object's `ro` flag. The Rust ports (the primitives of `prims::never_falls_back`) are
  proved against it; for the C++ primitives it is part of their contract
  (section 2.4, "Read-only objects"), proved per primitive for the
  objects since 2026-11-29 (branch proofs/prims-read-only) and for the
  bytes of read-only strings and byte arrays since 2026-11-30 (branch
  proofs/ro-bytes). Since
  2026-11-29 (branch proofs/read-only-theorem) this is a theorem over
  whole runs, collections included (`theorem_process_program_heap`,
  clause 7), conditional on that contract for the C++ primitives.
* **Machine-owned state.** It cannot read or write a task's stack field
  or id, and no primitive may create stack or task objects or change
  the machine-owned fields (`prim_heap_ok`); the machine's own task
  primitives do that.
* **Calls out.** The only way out of the abstract machine is the
  PRIMITIVE instruction. The spec treats a primitive as an oracle: any
  result within its contract (`prim_spec`; the default contract
  `prim_default`: objects are only added, classes do not change, the
  machine's objects are not touched, read-only objects are not changed,
  every object stays well formed, the result is a value of the new heap,
  out-of-memory results are resource errors). The theorem holds whatever a primitive does within that
  contract.

* **Which primitives the program can call** (a theorem since 2026-11-26).
  The untrusted policy allows 150 primitives (141 of the core module, 2
  bitmap, the 4 timer and 3 events primitives; `src/primitive_policy.cc`,
  counted from `UNTRUSTED_CORE`, `UNTRUSTED_BITMAP` and the whole-module
  list). The verifier checks every PRIMITIVE against that table
  (`PrimitivePolicy::verifier_arities`: allowed with the method's arity,
  denied, or absent), the core gets the same table and runs a primitive
  only where it allows it (proven), and completes a denied one with
  PERMISSION_DENIED and an absent one with PRIMITIVE_LOOKUP_FAILED itself.
  Programs do contain calls of denied primitives (the core library's
  `print` tries `write_on_stdout` and falls back to the system process),
  so they are completed, not rejected: the theorem is "only allowed
  primitives run", not "a program with a call of a denied primitive is
  rejected" (a denied or absent primitive is accepted with any arity; an
  index past the VM's table is rejected; the red-team batteries check the
  run-time denial, review/red-team/round4/ATTEMPTS.txt). What remains trusted is that the
  table lists the policy as intended (one C++ function makes it from the
  lists above) and that index (m, i) names the C++ table's primitive at
  (m, i) (section 2.4).

What is enforced by code but **not** part of the theorem:
* **What primitives do outside the heap** (time, timers, events,
  messages): not in the spec at all.
* **Messaging and services.** The message-type and target gate, send
  grants, service-registration privilege and service opt-in
  (`src/scheduler.cc`, `src/process.cc`, `lib/system/services.toit`):
  enforced and tested; parts of the C++ (mailbox admission arithmetic,
  delivery authorization) are model-checked with bounds
  (`mailbox_room`, `mailbox_delivery`, `scheduler_delivery`,
  `process_send` in `verified/cxx/annotated/run.sh`); the policy as a
  whole is not a theorem. The capability services (`services/`: storage,
  GPIO, I2C, network) are trusted Toit code: they key stored data and
  grants by the identity of the caller's image, which the system process
  derives from the VM-reported group id (`containers.identity-of`,
  `system/containers.toit`). The id of an image installed untrusted is
  its content id (the SHA-256 of its bytes, checked by the image writer,
  `system/flash/image_writer.toit`), so its author can't choose it;
  images installed trusted keep their installer's id, and the providers
  serve a sandbox by its image id only if the system checked that id at
  the install (a header flag set at an untrusted commit). The id has 128
  bits: two images an author built for it can share one (about 2^64
  SHA-256 computations) unless the installer compares the whole digest.
  Enforced and tested (docs/sandbox-policy.md, "Capability services"),
  not part of the theorem.
* **Resource bounds.** Heap quota, mailbox and message quotas, timers,
  one process per group, 2 s of uninterrupted run time, the sandbox heap
  floor on the ESP32 (docs/sandbox-policy.md). Enforced and tested; not
  proved, except two pieces since branch proofs/resource-bounds: the
  mailbox counters and quotas (clause 9: an inductive invariant of the
  C++ mailbox, model-checked, with its hypotheses), and the work between
  repeat points (clause 8: a spec-level theorem; the run-time limit is
  not a theorem; LOOP_REPEAT/LOOP_ARRAY let an accepted program run
  without reading the preemption flag until branch fix/loop-preemption
  made the verifier require their block call, section 7 item 12; UNWIND
  proved bounded since branch proofs/cpu-gaps, the task transfers proved
  bounded across tasks since branch proofs/cpu-transfers, by the number
  of tasks in the heap at the last read; that the core reads the flag at
  every checked point of a run proved since branch
  proofs/cpu-read-coverage). The heap
  quota is not proved (section 5, item 14). The spec's only bound is
  `small` (sizes below 2^30), which the core meets by stopping with out
  of memory.

### 1.4 Attacker model

The attacker supplies the program image and its certificate (any bytes:
the install-time checks treat both as hostile), the program's own copy
of the core library (it is part of the image), every argument of every
primitive call it makes, and every message it sends. It does not control
the firmware, trusted containers or the system process, the device's
flash outside its image, or the hardware.

### 1.5 Platforms and word sizes

* Verus checks the spec and core crates for 64-bit words (x86-64 host)
  and for 32-bit words (`--target i686-unknown-linux-gnu`, the stand-in
  for the 32-bit devices), the core in both configurations of its run
  loop (`verified/check.sh` sections `verus`, `verus32`). Counts after
  format 3, step 3 (branch format3/try): spec 1081 verified (both widths),
  core 1063 (64-bit) and 1065 (32-bit), core-split 1065 (64-bit) and 1067
  (32-bit), 0 errors (before, at ceadf1bdf: spec 1096, core 1103/1105,
  core-split 1105/1107; fewer items because the finally-record machinery
  is gone).
* The C++ proofs run for LP64 and ILP32 on Clang's AST of the host
  build with the default options, that is without the proved collector
  (section 2.1, "What the AST is of").
* The model-checker jobs (ESBMC, CBMC) of the C++: "ILP32" is 32-bit words
  with the **hosts'** 32 KB pages and the hosts' branches, not the
  devices' configuration (until branch audit/device-config-coverage,
  2026-12-02, every host family ran so only; earlier versions of this
  document called the heap jobs' ILP32 runs "4 KB"). Since then: the
  families whose code under test depends on the page size run as well
  with the devices' 4 KB pages (`ILP32-4k`: the heap-quota jobs and 44
  families declared `device_pages`), the families whose code under test
  has device branches that their property depends on run in the ESP32
  configuration (`ILP32-esp32`: the heap floor jobs and the mailbox
  delivery's floor test, with the firmware's platform macros and Kconfig
  values and `heap_caps_get_free_size` by its contract), the Xtensa
  `Utils::popcount` has its own job, and every other sensitive family is
  listed with its reason in `verified/cxx/annotated/device-coverage.txt`
  (covered by a device job of another family, not compiled for the
  devices, or the property does not depend on it); section `cxx-device`
  (`device-mc-check.sh`) fails when a sensitive family has neither.
* Build options of the model-checker jobs. Compiled with the proved
  collector (`TOIT_SANDBOX_RUST_GC`, `TOIT_SANDBOX_COPYING_HEAP`) are
  `gc-nodes*` and `heap-quota-rust-grow`, `-external`, `-step`; with
  `_GEN` too `heap-quota-rust-gen-grow`. No job is compiled with
  `TOIT_SANDBOX_RUST_GC_SWEEP` since 2026-12-26 (the jobs of the sweeping,
  evacuating and combined builds, `gc-rebuild*`, `gen-glue-*`,
  `heap-quota-swept-*`, `heap-quota-rust-comb-*`,
  `heap-quota-rust-evac-*` and `gc-sweep-tails`, were removed with their
  harnesses; `verified/cxx/harness/gen_sweep_glue.cc` is still in the tree
  but no job runs it). Each
  result is of the options it is compiled with: `heap-quota-rust-grow`
  and `-external` run `copying_cut_window`, whose text `_GEN` changes.
  Every other job is
  compiled with the default options, without the proved collector. 33 of those
  other families run a function whose text these options change. Their
  results are of the default options only, also where this document,
  verified/core/TRUSTED.md or verified/CONTRACTS.toml cites them without
  naming a configuration:
  `ObjectHeap::ObjectHeap`, `TwoSpaceHeap::allocate_new_space` or
  `ObjectHeap::allocate_raw` in `allocate-task`, `boxed-allocation`,
  `byte-array-initialization`, `core-entry`, `core-entry-checked`,
  `external-accounting`, `external-accounting-threads`,
  `external-blob-allocation`, `finalizer-queue`, `fresh-stack`,
  `gc-callable-finalizer`, `gc-current-task`, `gc-process-roots`,
  `heap-quota-external`, `heap-quota-floor-external`, `heap-quota-run`,
  `instance-allocation`, `internal-string-allocation`,
  `old-chunk-expansion`, `process-array-allocation`, `task-all-fields`,
  `task-id-exhaustion` and
  `task-retry-fields`; `ObjectHeap::gc` in `gc-process-epoch`,
  `heap-quota-gc-scavenge`, `heap-quota-limit` and `heap-quota-run`;
  `Scheduler::gc` in `scheduler-gc-scan` and `scheduler-worker-handoff`;
  `VmFinalizerNode::free_external_memory` in the four
  `gc-external-finalizer-*`, `heap-quota-refund` and `heap-quota-run`.
  With the proved collector the accounting of `heap-quota-external`,
  `-limit` and `-refund` has jobs of its own (`heap-quota-rust-external`,
  `-step`; 1.2); `old-chunk-expansion` and `heap-quota-gc-scavenge` are
  about the generational collector, which a heap in the copying mode does
  not use; for the others, among them the epoch's increment at a
  collection and the objects the native allocators build, no job checks
  the property in that configuration.
* Devices with untrusted installs exercised: ESP32-C6 (RISC-V), classic
  ESP32 and ESP32-S3 (Xtensa) (docs/format2-migration.md). No proof is
  per instruction set; the target compilers are trusted.
* The default ESP-IDF configuration does **not** enable the verified
  core (`TOIT_VERIFIED_CORE` defaults to `n` in
  `toolchains/idf/components/toit/Kconfig`); such firmware has no
  sandbox support either and treats untrusted launches and installs as
  the next item says. The claim is about firmware built with it.
* Sandboxes are a build option: Kconfig `TOIT_SANDBOX` (needs the core,
  default `n`), CMake `TOIT_SANDBOX` (default ON for hosts). The claim is
  about firmware **with** it; that configuration is the one proved, and
  the option changes none of its code (no theorem, trusted item or
  contract depends on it; no Rust feature differs). A firmware **without**
  it claims nothing about untrusted code because it runs none: every
  untrusted launch or start is refused with `SANDBOX_NOT_SUPPORTED`
  (`PrimitivePolicy::from_description`) before anything is allocated;
  every untrusted install that reaches the VM is refused with it
  (`V2Verifier::install_verdict`) before the image's header is written,
  and the system process refuses earlier, with `INVALID_IMAGE_ID`, an
  image whose id is not its content id; a commit of an image identical
  to an untrusted one already installed by an earlier firmware with
  sandbox support is not refused but writes nothing and returns that
  image's id, whose containers cannot start (docs/sandbox-policy.md,
  "Firmware without sandboxes"); the
  untrusted policy does not exist, and the verifier is not linked. What
  is still proved there is what holds for trusted programs on the same
  core: its theorems are stated for accepted programs, and trusted
  (first-party) programs, which run on the verified loop without being
  verified (the trusted token: we trust the compiler for first-party
  code, verified/core/EXPERIMENT-trusted.md), get exactly what they get
  in a firmware with sandboxes, no more and no less. `verified/check.sh`
  section `sandbox-off` builds that configuration on the host and tests
  the refusals (docs/sandbox-policy.md, "Firmware without sandboxes").

## 2. What the claim rests on

For each item: what would go wrong if it were false, how likely the
existing tests are to notice, and what would remove it.

### 2.1 Proof tools

| Item | If wrong | Evidence | Removal |
|---|---|---|---|
| Verus 0.2026.11.02 (VIR to SMT encoding, the mode checker, erasure) and vstd's axioms (`raw_ptr` `PointsTo`, `Seq`, `Map`; vstd 0.0.0-2026-11-01-0251 with `alloc` only, its lemmas verified in the gate: below) | a proof that does not hold; erased code that differs from the verified | `--no-cheating` cross-check of the escape-hatch audit; Verus' own test suite | accept as TCB (as seL4 accepts Isabelle) |
| Z3 (the solver Verus uses; also the IEEE binary64 checks of section `ieee`) | as above | none in this repository | accept |
| VeriFast (C) and its options `-fno-strict-aliasing -assume_left_to_right_evaluation` | a C++ proof that does not hold for the compiled code (C++11 leaves argument evaluation order unspecified; the VM is not built with `-fno-strict-aliasing`) | mutants (below); verified/CXX-ANNOTATED-PILOT.md argues each object word is accessed at one type | accept the tool; remove the options' gap by review rules or by porting the code |
| ESBMC, Frama-C/WP | bounded results only (below) | since 2026-12-03 (branch proofs/mutation-coverage) a mutant of every model-checker family (227 of 228; snapshot-reach, which checks the harness library itself, is listed with its reason), in every configuration class it runs in (LP64, the hosts' ILP32, the devices'), and of every property group of every harness (an assertion message's prefix, the unprefixed messages as one group; in the quota, floor and mailbox harnesses each message: 262 of 287 groups, the other 25 listed with their reasons), machine-checked at every gate run (`mutation-check.sh`, `mutation-coverage.txt`: a missing or stale entry fails), each mutant with a recorded killed run of the current text of its harness and change (the mutant ledger; the slow tier's mutant pass for the collector glue and the allocators). The mutants found three blind checks, now fixed: the not_oom property of timer.delete, timer.arm and events.unregister_monitor_notifier held vacuously (the harnesses' null object was never a heap reference; the exact results they also assert still excluded an out-of-memory error), and the mailbox jobs did not see a removal or a delivery that changes the queue before it takes the mailbox lock; no VM defect | accept the tools |
| The rendering tool `verified/tools/cxx_render.toit` (2609 lines, Toit, no proof) | the C that VeriFast proved is not what the C++ means | drift check (each sidecar's copy compared token by token with the source; committed renderings regenerated in the gate); 826 `static_assert`s on constants in 87 files, compiled for x86-64 and i686 (and for the three device configurations by section `cxx-device`); 2 drift self-tests; 5 rule-refusal mutants; 487 VeriFast mutant definitions in `run.sh` (367 before branch proofs/mutation-coverage; most must fail on both widths), each a reverted bug fix or a weakened check; one machine-code comparison (the finalizer unlink loop, Clang -O1, x86 only). Since 2026-11-28 every gate run records the counts (`cxx-evidence.txt` in the gate's log directory, printed by `tools/gate-commit.sh`; the gate fails unless every started mutant is killed): at 69abaa45b (gate/hardening with wip/collector-proofs a598374dc), render ok (82 sidecars), 2 of 2 drift self-tests, 500 entries, 384 mutants started (373 definitions), 760 mutant lines killed, 0 surviving, 1433 checks ok, 0 FAIL, 0 no verdict; on branch proofs/mutation-coverage (fast tier, 2026-12-03, with the model-checker families' mutants): render ok (86 sidecars), 668 entries, 744 mutants started, 1613 mutant lines killed, 0 surviving, 2461 checks ok, and the slow tier's mutant pass 291 mutant jobs killed | port the C++ to Rust (each port removes its rendering); an independent semantic check of the printer (compile rendered C and source C++ and compare behaviour on generated inputs) |
| What the AST is of | the C++ was rendered from Clang's AST of the **host** build with the default options (`-DTOIT_DEPLOY -DTOIT_VERIFIED_CORE`, x86-64 and i686: without the proved collector); the device compilers are not what was proved, and neither is the code that only a build with the proved collector compiles (its allocation path and its C++ glue) | since 2026-11-28 `verified/check.sh` section `cxx-device` compares on every change every rendered function's preprocessed tokens, host i686 against the ESP32, ESP32-C6 and ESP32-S3 firmware configurations (`verified/tools/device_config.sh`: the firmware's GCC and flags), the renderings' constant checks compiled for each device, and the ABI facts; every difference is listed in `verified/cxx/annotated/device-differences.toml` (an unlisted or stale one fails). Of 571 definitions 4 differ, alike on all chips (5 until branch proofs/primitive-leftovers): `v2_validate` (empty on the device), `OS::get_platform` and `OS::get_architecture` (host OS layer; the device's, in os_esp32.cc, are rendered from each firmware configuration's own Clang AST and proved with the two primitives: `prims/platform_esp32*.render`, `@device` sidecars), `shortest_significand` (trusted either way); `primitive_seconds_since_epoch_local` differed (errno instead of the tm_wday sentinel) and was a device bug (newlib sets no errno when mktime fails; fixed, the device compiles the proved text). The page size (4 KB on the devices, 32 KB on every host build) and newlib's 64-bit `time_t` are proved with the device values too (`run.sh` `device_entries`: heap/limits, heap/object_move, heap/scavenge_roots, model/objects, and since branch audit/device-config-coverage the 14 renderings that use a page-derived name of the model (the decoder, the encoder and its two traversals, ffi, sender, young-allocation, gc-mark-roots, gc-mark-process, gc-overflow-card, scheduler-gc-targets, array-new, array-new-allocation, process-ids: until then proved with the hosts' 32 KB only, although this row said nothing was); prims/local_epoch, prims/time_info). **Proved for the host configuration only** (against the device firmware of the same options): nothing any more among the renderings (was: `primitive_seconds_since_epoch_local`, `OS::get_platform`, `OS::get_architecture`, the local-time proofs, and until branch audit/device-config-coverage the page size of the 14 renderings above). **Not proved: the raw allocation of a heap in the copying mode.** A build with the proved collector (host `-DTOIT_SANDBOX_RUST_GC=ON`, with or without `TOIT_SANDBOX_RUST_GC_GEN` and `_SWEEP`; `_EVACUATE` was removed on 2026-12-26; device Kconfig `TOIT_SANDBOX_RUST_GC`; all default off) defines `TOIT_SANDBOX_COPYING_HEAP`. In it a heap in the copying mode (`TwoSpaceHeap::is_copying`) allocates with `TwoSpaceHeap::copying_allocate`, `allocate_new_space`, `copying_allocate_slow` and, with `_GEN`, `rust_gen_fresh_page` (two_space_heap.h, src/sandbox_gc.cc), not with `ObjectHeap::_allocate_raw`. In the copying mode are the heaps of untrusted processes (on the devices; on the hosts with `TOIT_SANDBOX_GC` naming the proved collector: `rust-inplace`, `rust-sweep`, `rust-inplace-minor`, `rust-minor-sweep`; the modes `rust-evacuate` and `rust-minor-evacuate` were removed on 2026-12-26), those of all format-2 processes, trusted ones included, with Kconfig `TOIT_SANDBOX_RUST_GC_ALL` or, on the hosts, one of these names with `-all`, and none on a host with `TOIT_SANDBOX_GC` unset. Of that path only the bump inside the allocation window is proved (`SemiSpace::try_allocate`, heap/semispace.render), and its accounting is model-checked (`heap-quota-rust-*`, section 1.2); that the words it hands out are the caller's alone is not proved. heap/young_allocation.render proves `ObjectHeap::_allocate_raw`, the allocation of the heaps not in the copying mode. The renderings that allocate (ffi/interpreter_v2.render, the message decoder, the allocating primitives) call `ObjectHeap::allocate_*` and `Process::allocate_*` by contract in every configuration; those contracts rest on the raw allocation. **The rendered functions under the option** (compared once, on 93a24ebd6, 2026-12-22; not a gate on this line): none of the 661 functions rendered from the host's AST has other preprocessed text in the host builds with these options (i686: the option alone, with `_SWEEP`, with `_SWEEP` and `_EVACUATE` (an option until 2026-12-26), with `_GEN`, with all of them) or in the ESP32, ESP32-C6 and ESP32-S3 firmware with `TOIT_SANDBOX_RUST_GC` or `_ALL` (each against its chip's default firmware); constants were not compared under these options; the experimental device build, outside this document's scope, has another `Process::should_allow_external_allocation`. Of the classes only `ObjectHeap`, `TwoSpaceHeap` and `Process` have another layout with the option (hosts, both widths, six units), and no rendering's constants depend on theirs. A function that a rendering calls by contract can have another body with the option: `Scheduler::gc`, under `v2_gc` in ffi/interpreter_v2.render, has. For the options of the model-checker jobs see 1.5; `device-mc-check.sh` (section `cxx-device`) fails when a rendering with a page-derived name is not verified with the devices' page size. For the model-checker jobs see 1.5. Reviewed, not mechanically checked: plain `char` is unsigned on the devices, int64 and double are 8-aligned, `int32_t` is `long` (56 ABI facts listed); device runs of the suites | (done: a Clang AST of the device configuration, `clang-ast.sh --device`, for the functions the devices compile otherwise) open: a rendering of the copying mode's allocation path from a build configuration with the proved collector, and a gate that compares every rendering under each claimed option (both on branch gc/alloc-sandbox-render, not merged) |

**What "proved" means: the Verus invocations.** A Rust proof of this
document holds when every one of the following invocations reports 0
errors (`verified/check.sh`, sections in parentheses; each is a part of
`verified/gate.sh`), and section `rlimit-margin` finds every verified
function within its resource margin in each of them. All use one Verus
executable, 0.2026.11.02.8bf68ee (`/opt/verus`, commit 8bf68ee741df,
toolchain 1.99.1), its Z3 4.16.0, and one vstd: crates.io
0.0.0-2026-11-01-0251 (the version every crate's `Cargo.lock` pins), with
its `alloc` feature only (what Cargo resolves for the core; the spec's
`std` is off there), edition 2021, verified by that Verus in the gate.
For the direct invocations `verified/tools/verus_target.sh` builds that
vstd (and `verus_builtin`) per target into `build/verus-TARGET` next to
a copy of the Verus executables (the installation's proc macros and Z3);
`cargo verus verify` builds and verifies it as a dependency. No
invocation passes `--rlimit`: a function's limit is 10 rlimit seconds
(3,000,000 Z3 resource units each), or N with `#[verifier::rlimit(N)]`
(three functions: `step::step_r` and `step::step_c` 200,
`readonly::lemma_step_ro` 60).

| Section | Crates | Target (`usize`) | Features and cfgs |
|---|---|---|---|
| `verus` | spec; core; core again with `split-loop` (the spec's exported metadata imported) | `x86_64-unknown-linux-gnu` (64 bits) | spec: none (its features only gate erased code); core: `checked-loop`, `layout-tables`, `preempt-a-lot` (debug builds' flag) |
| `verus32` | the same three | `i686-unknown-linux-gnu` (32 bits: the 32-bit host, the stand-in for the devices) | the same |
| `verus-cargo` | vstd, spec, core as Cargo builds them (`cargo verus verify` on `verified/core`; the ctest `verified_core_verify` runs the same command, the gate's host ctest leaves it out as this section's duplicate) | host (64 bits) | core: its default features `checked-loop`, `layout-tables`, without `preempt-a-lot`: the configuration of release host builds, verified only here; Cargo's rustc flags and crate metadata |
| `verus-gc` | the collector `verified/gc` (under Verus' default crate name `lib`, as `verified/gc/check.sh` always ran it; with `--cfg toit_gc_bridge`), the spec and the core imported from metadata exported without verification | both | the core's cfgs as in `verus` |

Not a proof: section `vmverify` runs the unit tests and a differential
sample of the VM's verifier glue (`verified/vmverify`, no Verus code);
the escape-hatch audit's `verus --no-cheating --no-verify` runs (section
`verus`'s 64-bit installation; `verified/gc/check.sh` section `audit` for
the collector) only report locations. Not verified directly: the device
configurations of the core (no `checked-loop`, no `layout-tables`; with or
without `split-loop`), which only leave code out (one `match` arm under
`not(feature = "checked-loop")` in `machine.rs` is compiled only there).

How this came to be stated (branch proofs/robustness, 2026-12-04): until
then the invocations differed by accident. Section `verus` used the
installation's prebuilt vstd (`/opt/verus/vstd.vir`: features `std` and
`alloc`, edition 2018, built by the Verus release and never verified by
the gate), `verus32` a vstd built from the crates.io sources with `std`
and `alloc`, edition 2018, verified, the ctest the crates.io vstd with
`alloc`, edition 2021, verified by Cargo, and the collector was not in the
gate (`verified/gc/check.sh`, run by hand, with the installation's vstd at
64 bits). The vstd **sources** were the same: the crates.io package is
cut from Verus commit 9efe4d942e35 (a version-bump commit beside the
main line), the installation from 8bf68ee741df, and their `source/vstd`
and `source/builtin` trees are identical (git trees 63d4b2526a29 and
aee8c2a2bd36; the three commits in between change only `rust_verify`,
the `--no-cheating` flags and an `assume_unsupported_attributes` escape
hatch, and version strings); the package's `.rs` files are byte for byte
the tree's. What differed was the build: `std` (more axioms and broadcast
lemmas in every query's context) and the edition. That alone moved
proofs: twice in one day a function went past its limit in only one
invocation (`walk::walk_method` 3 M to more than 300 M units under the
ctest; `step::step_r` 11 times more expensive in the 32-bit split loop).
With one vstd, the 64-bit spec run gives exactly the ctest's resource use
for all 1150 of its functions (before: 528 equal); the remaining
differences between invocations are deliberate (word width, features).
The pinned vstd verifies 1950 functions (2159 with `std`). Kept as two
required checks, not merged: `verus-cargo` is the only invocation of the
release configuration (no `preempt-a-lot`) and the only one that runs
Verus the way Cargo builds the crates; `verus`/`verus32` the only ones of
`preempt-a-lot`, `split-loop` and 32-bit words.

**The resource margin** (`verified/tools/rlimit_margin.sh`,
`verified/RLIMIT.toml`): no verified function of the spec, the core or
the collector may use more than 50 % of its limit in any of the
invocations above (from their `--output-json --time-expanded` output, no
second verification), unless the allow-list admits it (an entry with a
reason and a cap, failing when it goes stale). A function near its limit
is the one that fails after an unrelated change; 50 % leaves a factor of
two. Measured at the branch's head, for the 174 functions that use at
least 1 M units and are verified in more than one invocation, the ratio
of the most to the least any invocation used is 1.05 in the median, 1.51
at the 90th, 1.76 at the 95th and 2.71 at the 99th percentile, at most
3.56 (`loader::prepare`, 64 against 32 bits): a factor of two covers the
usual spread. The outliers (100 times for `walk_method` with the other
vstd, 16 times for `step::step_machine` between the widths, a proof of
the collector that fails when only the crate's name changes, `lib` to
`toit_gc`) no threshold catches; running every invocation does. The gate
prints the ten closest (`rlimit-evidence.txt`); at the branch's head the
allow-list is empty and the closest is `loader::prepare` at 46.1 %.

**Why a proof can depend on a name** (branch proofs/robustness-2,
2026-12-04). The collector's `statement::collect` verified with the
crate named `lib` and failed with `toit_gc` (and later, unrenamed, once
the generational modules joined the crate). Verus' queries for the two
names are the same SMT text up to the names: the transcript of module
`statement` (`--log smt`), with `toit_gc` renamed back to `lib`, is token
for token the other one (173,076 tokens). Replayed in Z3 4.16.0 alone,
its eight queries spend the same resources for the first five whatever
the crate is called and then diverge; the last one, `collect`'s, is
proved with the names `lib`, `aaa` and `toit_gc` and given up
(`unknown`, under its limit) with `liz`, `zzz` and `toit_gb`. So it is
Z3's search (its order of matching and case splits follows hashes of the
terms, which include the symbols' names) and not Verus' encoding that
changes, the "rename" perturbation of the studies of SMT instability
(Mariposa); a proof near the edge of what the solver finds passes or not
by the luck of the names, as with another random seed. Remedy: make the
query easy rather than lucky. In `collect` the failing step was
`collected_pages` from the facts the function had just proved (stated
for `t.tn`, needed for `w.pages`); `statement::lemma_collected_pages`
does that step in a query of its own. Since then `collect` verifies with
the crate names `lib`, `toit_gc` and `zzz`, both widths, in module order
and alone, and (as `lib`) with Z3 seeds 1 to 3, at 23-34 % of its limit
(before: 30-46 % where it passed; alone it failed with every name and
width). Left: `slide::slide` uses 21-52 % of its limit depending on the
name (41 % under `lib`); 53 % of its quantifier instantiations are
`fpages_ok`'s pairwise ordering of the from-pages (a trigger on two page
starts: every pair of them), and hiding `fpages_ok` there left a loop
invariant unproved; `statement::lemma_objs` fails with seed 3 at 32 bits
(3.9 M units: given up, not out of resources). Seeds and names are not
gate invocations; the margin check keeps the gate's own ones at a factor
of two.

**The stress run** (`verified/tools/proof_stress.sh`, `verified/check.sh
--only proof-stress`; not part of the gate: most of an hour) turns that
fragility into a number. It re-verifies the top-level theorems of
`verified/THEOREMS.txt` and the 20 functions closest to their limit in
the margin check's table, each in its whole module (the order and solver
process of the gate), in the gate's direct invocations (spec, core, core
with `split-loop`, collector; 64 and 32 bits), under every combination of
a Z3 seed (Verus `--smt-option smt.random_seed`, 0 is Z3's default) and a
crate name (`--crate-name` of the crate verified: every one of its
symbols renamed in the queries; the gate's name is one of them). Neither
option changes what is verified: the crates' text, vstd and the imported
crates are the gate's. It prints per function the share of variants it
verified in and the least and most units it used, lists any other
function of those modules that failed in a variant, and fails on either;
its self-test gives a scratch lemma a limit between the least and the
most it uses under four seeds and requires the run to report it. What a
pass shows: no chosen proof depends on Z3's luck within these variants
(it does not show more seeds or names would pass). It is to be run before
the integration branch advances over a proof change in the core or the
collector, and at least weekly (as the slow tier's mutant pass). First
full run (branch proofs/stress, 3 seeds by 3 names, 8 configurations, 72
verifications, 44 min 28 s wall with two at a time on the shared gate
machine): the 90 chosen functions verified in every variant (the
widest spreads of units: `slide::slide` 3.0 times, `places::do_obj` 4.5,
`loader::prepare` 3.6, `step::step_r` 2.9); of the other 843 functions of
their 36 modules (22,230 verifications in all) three verifications
failed, all in the collector: `slide::slide_obj` with seed 2 at 64 bits
(two names) and `statement::lemma_objs` with seed 2 under a renamed crate
at 32 bits. None of the spec or the core.

The gate (`verified/check.sh`) runs Verus (both widths), the audit, the
contract table, the layout table and the epoch on every change; with
`--tests` the C++ matrix's fast tier, the device checks (`layout-device`,
`cxx-device`, `xtensa-codegen`) and the test batteries. The slow
tier (`--slow`) cannot pass today (section 2.6).

### 2.2 Compilers, runtime, hardware

| Item | If wrong | Evidence | Removal |
|---|---|---|---|
| rustc / LLVM for x86-64 and RISC-V | wrong code for verified Rust | none beyond tests (as for every Verus project) | accept |
| The Xtensa Rust toolchain (`toit-esp`, our fork of esp-rs with the four fixes, docs/xtensa-rust-toolchain.md) | known wrong-code bugs of the esp-rs fork (llvm#139, #140, #142, rust#278; verified/XTENSA-RUST-FIXES.md); unknown ones | since 2026-11-28 on every change (`verified/check.sh` section `xtensa-codegen`): the library as the firmware links it, in every default configuration of both Xtensa chips (ESP32 core and verifier at opt s, whole and split loop; ESP32-S3 core s, verifier z), built with the pinned toolchain release (another toolchain is refused), scanned for the code each bug miscompiles (IR: over-aligned locals, frame pointers, variable allocas, parts of a global's address, FFI signatures; assembly: SP writes and moves) plus the #139 differential compile, after a self-test of every rule against the bugs' reproductions; the rules are in verified/core/TRUSTED.md section 2. Before, the check was not in the gate and built the library without the rustflags of `.cargo/config.toml` (1,340 bytes of text different from the firmware's) | accept the fork |
| GCC (ESP-IDF toolchains), Clang (host) for the C++ | wrong code for the C++ that the proofs assume or prove | tests | accept |
| ESP-IDF, FreeRTOS, drivers behind the allowed timer/event/clock primitives | memory corruption from below | tests, device soaks | accept as TCB |
| The chip (memory, MMU/flash mapping, no faults) | anything | none | accept; hardware faults are out of scope |

### 2.3 Trusted Rust (`verified/TRUSTED.toml`)

247 allowlisted items with 300 occurrences in four crates (each with a
justification and an exact count; unlisted occurrences fail the gate;
counted 2026-12-29 from the file's entries and their `count` fields at
4ba75b7be): core 137 items (147 occurrences), spec 60 (60), vmverify 42
(44), gc 8 (49); before the commits of 2026-12-26 247 items with 301
occurrences (core 136 items, 146 occurrences; gc 9 items, 51
occurrences); before the proved minor, sweeping and evacuating collections
242 items with 271 occurrences (core 147 occurrences: stage D of the
generational collector took one `assume_new` from `Heap::new`, the
card-byte permissions now being part of the heap model; gc 4 items with
20 occurrences); before branch loader/proved 228 items (core 128, spec 52, vmverify
44, gc 4), before branch loader/entry-cost 238 (core 132). Of the gc
crate's items, four are linked only into host VMs built with the CMake
options TOIT_SANDBOX_RUST_GC_GEN (`entry::derive_scavenge`, `external_body`
and `assume_new` with 24 occurrences: the minor collection's derivation
point, gc/TRUSTED.md section 11, which hands over permissions and no heap
model; the C entry `toit_gc_collect_minor`) and TOIT_SANDBOX_RUST_GC_SWEEP
(the C entry `toit_gc_collect_sweep`), each default off (and into the
experimental device build, Kconfig TOIT_SANDBOX_RUST_GC_EXPERIMENT, which
never calls them); the collections
behind them are the sweep, proved to be a spec collection (`gc_equiv_trans` (2)), and the minor collection, proved memory-safe only [after gc/scavenger-fixes] (section 2.8). Branch
loader/entry-cost (the load record, format note 24) added four core
items: `toit_v2_prepare` (`plain_rust_item` and `unsafe`: the image and
policy derivation `toit_v2_run` had, moved to the group's creation),
`load_key` (a copy of the context's key fields) and a compile-time size
assertion; the one new trusted statement is in `toit_v2_run`'s text: the
C++ hands back the record `toit_v2_prepare` wrote. Branch loader/proved
replaced broad items by narrow ones: out went `from_vm.rs` (one
`plain_rust_file` of 809 lines and four `unsafe` items), the three
`assume_new`s of `toit_v2_run` (one item), `Accepted::trusted_program`
and two vmverify `unsafe` items; in came the four `image::cast_*` views
(external_body and unsafe each: 8 items), `loader::Recorded::untrusted`
and `trusted_program` (the verdict record's meaning), `Table::from_slice`
and `from_slice_even` (two derivation points with specified values) and
three vmverify FFI `unsafe` items (the image slice). There is no `assume`,
`admit`, `axiom` or `truncate`; two `external_body` proof functions are
axioms in effect (`view::inline_page_metadata`,
`step::trusted_field_accesses`, the latter only for the unchecked mode
of trusted programs).

| Crate | Kinds |
|---|---|
| core (136) | 45 `external_body`, 43 `plain_rust_item`, 35 `unsafe`, 8 `assume_new`, 2 `assume_specification`, 1 `plain_rust_file` (`machine.rs`, the checked loop, not built on devices), 1 `global_layout`, 1 `exec_allows_no_decreases_clause` (the run loop: no termination claimed) |
| spec (60) | 17 `plain_rust_file` (the reference interpreter, command-line tools, certificate inference and encoder for hosts), 16 `external_body` (9 in `xvec.rs`, 3 in format 1's `exec_step.rs`, 4 `image::cast_*`), 12 `unsafe` (`xvec.rs`, `image::cast_*`), 7 `cfg`, 5 `plain_rust_item`, 3 `uninterp` |
| vmverify (42) | 11 `plain_rust_file` (FFI, diagnostics, test support; no conversion any more), 30 `unsafe`, 1 `cargo_metadata` |
| gc (8; 4 in a VM built without the hosts' options TOIT_SANDBOX_RUST_GC_GEN and _SWEEP) | 2 `external_body` (`entry::derive`, the full collections' derivation point, gc/TRUSTED.md section 10; `entry::derive_scavenge`, the minor collection's, section 11, TOIT_SANDBOX_RUST_GC_GEN), 2 `assume_new` (18 occurrences: the ghost state of `derive`, among them the FreeRun output buffer of a sweep; 24: the permissions of `derive_scavenge`, no heap model), 3 `plain_rust_item` (the C entry `toit_gc_collect_inplace`; and `toit_gc_collect_sweep`, `toit_gc_collect_minor` in the hosts' sweeping and generational builds), 1 `global_layout` (2 occurrences) |

What they amount to (verified/core/TRUSTED.md section 0 and 6):

* **Derivation points**: where VM memory becomes a permission
  (`Table::from_raw`, `Globals::from_raw`, `StackMem::from_stack`,
  `Heap::new`, `Runtime::allocation_window`, `inline_page_metadata`, and
  the views handed out after every call that may collect; 6
  `assume_new` occurrences at these points: `Table::from_raw` 1,
  `Globals::from_raw` 1, `StackMem::from_stack` 2, `Heap::new` 1,
  `Runtime::allocation_window` 1; with the loader's `Table::from_slice`
  and `from_slice_even` and `machine::run`'s (below), 9 in the core).
  Assumed: the VM's memory is well
  formed now, with the values the heap model says, under one card-table
  bias for the whole run. If wrong: the core's in-bounds proofs are about
  memory that is not the object. Note that through vstd's `raw_ptr`
  axioms every assumed permission is also non-null, aligned and disjoint
  from every other live one; permissions that overlapped in reality
  (say, a program table inside program-heap storage) would make the
  ghost context inconsistent, so the proofs of the affected code would
  hold vacuously, not merely be wrong at one access. Tests: layout check,
  `TOIT_V2_VALIDATE` (weak: plausibility of stack slots, hosts only),
  ASan fuzzing.
* **The run loop's precondition at its call site**: `run_loop` is called
  from plain Rust (`machine::run`); `theorem_process` shows its
  precondition holds on every run given `loaded` and `resumed`, and
  those two are established by the trusted glue (the `assume_new`s of
  `toit_v2_run` and `machine::run`), not checked.
* **The FFI boundary**: the leaf contracts of `gc_allocate_instance`,
  `gc_allocate_double`, `gc_allocate_exception`, `gc_grow_stack`,
  `gc_call_primitive` and the allocator entries, each "the views
  represent a state that collections reach from the one before, with the
  spec's effect". Their C++ sides are partly proved (section 2.4); the
  contract table (`verified/CONTRACTS.toml`) is checked against both
  sides by the gate.
* **Loader** (since format note 24, branch loader/proved): the verifier
  and the core read the same image bytes with the same proven reader
  (`toit_spec::v2::image`); the core's tables are views of those bytes
  and its abstract program, certificate and mode come from `image_ok`,
  so `prog_rel` and `loaded` are proved (`loader::theorem_loaded`), not
  assumed. What stays trusted: (1) the verdict record's meaning
  (`loader::Recorded::untrusted`): the bytes after the allocation header
  are the bytes `image::verify_image` accepted, under this epoch, with
  the policy table the context passes (binding: the verdict bit and its
  epoch in the header, or, after a firmware update, a record of this
  epoch and of the header's checksum in the kept certificate block's
  verdict log, written by `PRIMITIVE(spawn)` only after this firmware
  verified the program again and only if the registry's flash was not
  written during that verification, or the RAM verdict cache's entry for
  the boot (the same rule, a failed write of the record allowed for),
  bound to the image's bytes and cleared by every flash write that
  overlaps the allocation; the decision code (`FlashAllocation::
  kept_certificate_block_size`, `program_reverified`,
  `record_reverification`, `reverification`, `keep_reverification`) is
  model-checked for logs of up to three slots, two for keeping a verdict
  (verified/cxx/harness/verdict_log.cc: a log is granted
  only if it is erased and inside the block, records go only into it, a
  start without verification takes only a whole record of this epoch
  and image or the cache's entry, a record cut short matches nothing
  else) under three stated conditions: every firmware that can run the
  registry counts the log's pages in the image's allocation (C1), no
  installer sets the log's flag bit (C3; images installed by firmware of
  d5a355134..4ba75b7be are excepted, D4), and the registry's flash is not
  encrypted (D2); the checksum over the bytes (the log is outside them),
  the program's bytes written only by the install path, the install
  size equal to the header's size; hosts verify at launch); for trusted
  programs `Recorded::trusted_program`
  (the compiler); (2) the derivation of the image memory: one byte slice
  per side (`vmverify::ffi::image`, `core::ffi::image_slice`), the typed
  views `image::cast_*` (an aligned in-bounds part of the slice is the
  little-endian array of its elements) and `Table::from_slice` (the
  permissions of a table are those of its slice, and no other live view
  covers it: the image's tables and program-heap objects do not overlap);
  (3) `loader::started`: `prepare_process_v2`, the copy of the initial
  globals and `Heap::new` give the initial state, with the program heap
  at the image's addresses; (4) since the load record (format note 24,
  2026-11-29: the program is loaded once, when its process group is
  created, not at every process entry) the persistence of the record: the
  C++ hands back the record `toit_v2_prepare` wrote, unmodified, and the
  image and policy tables do not change while the group lives (the
  record's meaning, `load_ok` of its key, is a proved type invariant of
  `loader::LoadRecord`; `loader::recall` checks the key against every
  entry's context; a statement about C++ memory written once, weaker than
  the one between runs below). No longer trusted: `from_vm.rs` (deleted),
  the C++-computed table pointers (`v2_program_tables` passes only the
  image and the globals), the agreement of object numberings, the
  context's `unchecked` field (the mode is the verdict's), the three
  `assume_new`s of `toit_v2_run`.
* **Between runs** (`machine::run`'s `assume_new` of the ghost state): the
  scheduler resumes the state it saved, after collections, and nothing
  but collections touches a suspended process' state.
* **Configuration**: Verus checks the core with the features
  `checked-loop`, `layout-tables` and `preempt-a-lot`; device builds leave
  them out (which only removes code). The layout check runs on host
  builds; since 2026-11-28 section `layout-device` also compares, for the
  ESP32, ESP32-S3 and ESP32-C6 and without hardware, the core's whole
  layout table as the device's Rust toolchain builds it with the C++ as
  the firmware's GCC and flags compile it (398 values: constants, FFI
  struct sizes and offsets, opcode numbers and lengths; 186 primitive
  arities; LAYOUT.toml's 32-bit values): all agree, and all equal i686's.
* **The verification epoch** (installed verdicts are valid only under the
  epoch that computed them) hashes the spec crate, vmverify, the core's
  `theorem.rs`, `ffi.rs`, `abs.rs` (`prog_rel`), `exec.rs` (`refines`,
  `inv`, `policy_rel`), `view.rs` and `layout.rs`, the C++ install-time
  checks, `src/interpreter_v2.cc` (the context the core gets) and
  `src/primitive_policy.*` (the policies' verifier tables) since
  2026-11-26, and since 2026-11-28 (coverage audit) `src/top.h`,
  `src/entry_points.h` and `src/objects_inline.h`. Every other header the
  C++ inputs include is listed with the reason it is not an input (33:
  runtime, messages, collector, format 1, image storage), and the epoch
  self-test checks that list against the include closure (a new header
  must be reviewed). Not inputs by design: the core's implementation
  modules (proved against the inputs), build configurations, the
  certificate emitter (its output is attacker input). Epoch 5b1bb88e (with the merge of wip/collector-proofs a598374dc).
* **Not memory**: preemption watermark, floating point (`prims/fp.rs`,
  the spec's uninterpreted float functions), the word size, pointer
  arithmetic provenance (`assume_specification` of `wrapping_add`,
  `wrapping_offset`), one aligned 16-bit load.
* **Trusted programs**: `Accepted::trusted_program` lets trusted
  (first-party) programs run on the same core without verification on
  devices (`V2MethodTable::trusted_on_verified_loop`). A miscompiled
  trusted program can corrupt the VM, including untrusted processes'
  memory: **trusted containers and the system program are in the TCB.**
  Known behaviours of ill-typed trusted code (none of them reachable by
  an untrusted program, which the verifier must accept first):
  * On the verified loop (the default for trusted programs), an
    ill-typed program can crash the VM: for example `LOAD_NULL; TRY`
    (a TRY whose operand is no block) faults in `rnonlocal::op_try`
    (SIGSEGV; red-team round 5, format note 23).
  * On the checked loop (`machine.rs`, trusted programs with
    `TOIT_TRUSTED_CHECKED_LOOP`; not built on devices), every stuck state
    of the spec is a run-time check except the provenance of block
    references and unwinding tokens, which are smis in memory: a smi where
    the spec has one is decoded and what it names is checked, so the step
    is a different but memory-safe one (a forged normal-completion token
    continues after UNWIND, a copied exception token rethrows;
    verified/core/TRUSTED.md section 4). This concerns trusted programs
    only: for a verified (untrusted) program the verifier's kinds exclude
    these states (a token or block slot cannot be written, copied or
    forged: `Kind::Token`, the TRY/UNWIND rules), and the theorem covers
    it.

### 2.4 C++ that the claim assumes

The core's leaf contracts make the following C++ part of the TCB unless
proved. Status from `verified/cxx/annotated/README.md` and
`verified/CONTRACTS.toml`; counts checked by the gate's `contracts`
section at this commit.

| Component | Proved | Assumed or only tested |
|---|---|---|
| Collector | VeriFast (unbounded, both widths): marking, scavenging, root processing, object moves, stack relocation, mark bits; Frama-C/WP: page scan; many ESBMC fixtures (bounded) | **that a collection is `gc_steps`**: root completeness, preservation of the reachable graph, all live references registered; the assumptions `gc_equiv_trans`, `stack_copy_equiv`, `gc_owns`; the heap and stack bridges of CONTRACTS.toml. A Rust young-generation copy was proved in a pilot (`gcbridge::lemma_collected`); the plan is a Rust+Verus collector, present as `verified/gc` behind the opt-in TOIT_SANDBOX_RUST_GC (default off; assumptions `sandbox_gc_roots`, `sandbox_gc_verdicts`), whose compacting collection is proved to be `gc_steps` (the only one a device build reaches), and on hosts its minor and sweeping collections behind the CMake options TOIT_SANDBOX_RUST_GC_GEN and TOIT_SANDBOX_RUST_GC_SWEEP (default off; the sweep proved to be a spec collection (`gc_equiv_trans` (2)), the minor collection proved memory-safe only, its `gc_steps` UNPROVED [after gc/scavenger-fixes]; assumptions `sandbox_gc_sweep_verdicts`, `sandbox_gc_minor_verdicts`; section 2.8) |
| Allocator | VeriFast: semispace, young allocation (heaps not in the copying mode), free lists, remembered cards, limits; ESBMC fixtures (of the default options, 1.5; of the copying mode's allocation the accounting only, `heap-quota-rust-*`) | with the proved collector the copying mode's raw allocation (`TwoSpaceHeap::copying_allocate`, `copying_allocate_slow`: that the words handed out are the caller's alone; 2.1, "What the AST is of"); raw space and its relation to the abstract heap (establishing `heap_model_ok`), address-to-metadata mapping, OS page providers, contract-only `allocate_instance`, `allocate_double`, `allocate_large_integer` |
| Scheduler | VeriFast: ready queue, workers, targets; ESBMC (bounded): GC barrier, delivery, teardown, spawn, notify, timer dispatch | `resumed` as a whole; notifier locking and lifetime; locks and the OS modelled at call boundaries |
| Messages | VeriFast: encoder (every write checks the buffer it is given), decoder (the header bounds every read, for any message; the table every block), receive ownership, sender; since branch core/string-content-2 also what a message holds, encoder to decoder: every out-of-line block has the size its table entry states, one byte more for a string, and is written (before, the assumed contract of `allocate_external_string` took any block, and an object longer than its block would have verified; that a message reaches the decoder as the encoder left it is by reading); since branch ipc/prove-assumptions without the seven IPC assumptions (`two_pass_room`, `ipc_begin`, `ipc_room`, `ipc_pointer`, `ipc_external`, `ipc_length`, `ipc_end`), replaced by a message format with a header and a table of blocks (docs: verified/cxx/annotated/README.md, "The message format") | `gc_owns` (GC-class) and its counterpart: nothing frees the memory of an object whose finalizer bit is clear; the contracts of `ObjectHeap::allocate_external_string` and `allocate_external_byte_array` (`decoder/external_blocks.h`; by reading of their bodies in src/heap.cc, pinned in verified/core/TRUSTED-CXX-BODIES.txt, and of `ByteArray::_initialize_external_memory` and `String::_set_external_address`): the new object is external, its address word is the block it is given, a byte array's external tag is `RawByteTag`, and the C library's block with its bytes past the content is lent to the object (`lends_block`); that a malloced block is named by its address (`model/c_malloc.h`); after a failed decoding the objects made are emptied and their finalizer bits cleared (`disown_external_memory` and `HeapObject::clear_has_active_finalizer`, rendered), they leave the heap of the proof with nothing of the old heap referring to them, and their blocks are the message's again (proved: `block_given_back`, which requires the bit clear, is proved in `decoder/given_back.c` against `lends_block`'s definition, which only that file has (by review), and VeriFast checks that proof against the lemma's contract in `decoder/external_blocks.h`, where the predicate is abstract, so a proof that includes only that header can neither open it nor have VeriFast open it: negative tests `lent-block-opened` and `lent-block-auto-opened`); the mailbox model handing a message (`msg_whole`: buffer, header and table, blocks and what they hold) from sender to receiver; the embedder's data given to `toit_msg_notify` and `toit_msg_request_reply` (include/toit/toit.h): for a non-zero length, non-null data is a `malloc` block of at least that length, all written, and for length 0, non-null data is a `malloc` block (`ext_data`, the requires of `ExternalSystemMessageHandler::send_` and `reply_rpc`; since branch fix/external-empty-message these refuse null data of a non-zero length with `MESSAGE_INVALID_DATA` before anything is encoded, and send data of length 0 as an inline empty byte array without a block, freeing non-null data where a block would have been handed over or freed: proved, mutants `sender-null-data-accepted`, `sender-reply-null-data-accepted`, `sender-empty-as-block`, `sender-empty-freed-on-failure`; that the two C API functions, which are not rendered, call them with `free_on_failure` false and free the data themselves on an error when their own `free_on_failure` is set (otherwise the caller keeps it) is by review); the encoders of `process_send` and spawn (their buffer and hand-over not rendered; their writes are proved to stay in the buffer they give the encoder); the effective type of words written with `memcpy` (`words_typed`) |
| Install-time checks | VeriFast: `builtin_classes_error`, `has_valid_error_roots`; ESBMC: the builtin-class check on both widths; Frama-C/WP: the record validation loop; Verus: the whole verifier, since format note 24 including the reading of the image (`image::verify_image` accepts only if `image_ok`: the layout of every table, every object decoded in place, no overlapping tables or objects, the builtin roots, `loaded_ok`, `table_ok` and `accepts` by the single-pass `v2::walk`), and the C++ runs the same proven layout check (`toit_vmverify_layout`) before it reads an image | that every untrusted process runs a table that passed `v2_verify` (reviewed); the deleted `builtin_roots_error` (no verdict) and `image_layout_error` (no LP64 verdict) are not needed any more |
| FFI glue | VeriFast: `interpreter_v2` glue, `toit_v2_allocate_exception` with `v2_copy_byte_array_content` included (CONTRACTS.toml `gc_allocate_exception`); ESBMC: core entry (bounded) | the exception trace encoder `v2_encode_exception_trace`: a trusted `@render`, its contract assumed (`ffi/interpreter_v2.render`; the `ProgramOrientedEncoder` is not proved) |
| Primitives (the untrusted set) | Since 2026-12-26 the ported primitives (`prims::never_falls_back`, 117 entries) never run their C++ body for untrusted code: `rust_primitive_r` proves `!(res is Fallback)` for them, a port that needs memory returns `NeedsGc` with the machine unchanged, and the caller collects and runs the port again. Each port is proved in Verus to be memory-safe, to keep read-only objects (`prim_heap_ok`) and the accounting, and to return a well-formed value (`prim_post`, `res_ok`); a port's RESULT is proved against `core_contract` (`verified/spec/src/v2/prim_core.rs` and, since branch core/prim-contracts, the family contracts in `prim_core_format.rs`, `prim_core_read.rs`, `prim_core_misc.rs`, `prim_core_string.rs`, `prim_core_bytes.rs` and `prim_core_utf.rs`) for all 117. These contracts leave part of the result open: `float_sqrt` (a freshly boxed double, not which); `string_hash_code` (a value from 0 to 0xfffe, not which); `list_add` on a list whose backing is not an array (INVALID_ARGUMENT, or for a large array some element stored, not which; where the C++ stores into another backing, a byte array, a byte-array slice, a copy-on-write byte array whose mutability flag is not `false` or another list, the port fails, which the contract allows: docs/sandbox-policy.md, "Where format-2 results differ from format 1"); `rebuild_hash_index` after a failure (not the partial index); a blob argument that may be a byte array without bytes in the model (TRUSTED.md V5): the primitive's error or its result on no bytes; `byte_array_length` and `byte_array_is_raw_bytes` of such an array (a non-negative smi, OUT_OF_RANGE or WRONG_OBJECT_TYPE; either boolean); a mutable-blob argument that is such an array (a failure or the result on an empty destination, heap unchanged); and an immutable copy-on-write destination whose backing has no bytes in the model (not stated). The float operations `float_add` … `float_mod` are stated through the trusted ensures of `fp::binop` (verified/core/TRUSTED.md, Float operations). The VeriFast renderings of their former C++ fallbacks were deleted. The primitives that are not ported keep their C++ bodies and the VeriFast or ESBMC checks of section 2.4 | UNPROVED: the open parts of the ports' contracts listed in the previous cell; ASSUMED: the trusted ensures of `fp::binop` (a function of its arguments); open parts of proved ones (`process_send`'s graph correspondence) |
| Read-only objects (`prim_heap_ok` keeps them, since 2026-11-26) | the Rust ports of `prims::never_falls_back` (Verus: every heap update of a port goes through `prims::lemma_post_update`/`lemma_post_content`/`array::lemma_post_set_*`, which require a mutable object, and a writable content view is of a mutable object, `view::content_ok`). Since 2026-11-29 (branch proofs/prims-read-only) the C++ primitives per primitive, for the objects: the postcondition `ro_kept(process, objs, H, H2)` (`model/objects.render`: every object of the heap before the call that lies in the program heap, `Process::on_program_heap`, has the same header, length, fields or elements, auxiliary words and number after it, for every result) in the VeriFast contract of all 97 rendered C++ bodies an untrusted program can reach (stated, or the heap handed back unchanged, or no heap held; the writers derive it from `mutable_byte_content`'s program-heap check, the fills of new arrays from the new object, the finalizer primitives from their keys; 34 mutants `ro-kept-*`, one per rendering, each writing a program-heap object on a success path), and `CXXV_RO_KEPT` snapshot properties in the ESBMC jobs of the 11 bodies VeriFast does not render (process_send, timer.init/create/arm/delete, events.read_state/register_monitor_notifier/unregister_monitor_notifier, task_new, task_transfer, encode_error: the arguments that can be program-heap objects compared word for word on every path; a program-heap object is never a resource proxy, the image check admitting external bytes only tagged RawByteTag; 5 mutants, one per family); the other 42 C++ bodies never run for untrusted code (`prims::never_falls_back`). Machine-checked tally: `contract_check.toit`, CONTRACTS.toml `[prim_readonly]` (objects: 97 verifast, 11 esbmc, 42 unreachable, 0 assumed). Since 2026-11-30 (branch proofs/ro-bytes) the bytes of read-only strings and byte arrays too, which `oinfo` does not hold: VeriFast's heap predicate holds the body of every program-heap string and byte array (its bytes, internal or external, its length, address and hash words) at half (`model/objects.render` `body_share`; the process predicate ties the range to `in_program_heap`), so no rendered body can write it and the half it returns is unchanged on every path (the soundness argument: README "The read-only clause", the bytes); the 9 primitives that write bytes of an existing object (`byte_array_at_put`, `byte_array_replace`, `put_uint_*`, `put_float_*`, `string_write_to_byte_array`, `byte_zap`, `blit`) obtain a whole content chunk only for a destination outside the program heap (`mutable_result`, `byte_array_at_put`'s check), the fills of new strings and byte arrays only for the new object (one ghost step each); 34 mutants `ro-bytes-*` (a program-heap byte written: "Assignment requires full permission"), with a control that verifies after the program-heap check; the 11 ESBMC jobs compare the bytes of every argument that can be a program-heap string or byte array (process_send's int arguments since this branch three words of each kind; mutant ro-bytes-process-send), and timer.arm's deadline (a large integer it only reads) by the job timer-arm-deadline (LP64 in the slow tier). Tally (bytes): 97 verifast, 11 esbmc, 42 unreachable, 0 assumed | the allocators that the primitives call (contract only, TRUSTED.md V2, as for the objects) write no program-heap byte: they receive the heap, and with it half of every program-heap blob's body. And, as for every clause of the primitive contract, the seam: that a C++ primitive's VeriFast contract (over `H` and `in_program_heap`) is the spec's completion (over `h[i]` and `ro`), `gc_call_primitive` (the `heap` bridge of CONTRACTS.toml; `heap_model_ok`: read-only objects are exactly those in the program-heap range). The run-level theorem `theorem_process_program_heap` (clause 7) consumes exactly this clause (`h[i].ro ==> h2[i] == h[i]` of `prim_heap_ok`, with `h.len() <= h2.len()`). Hardening tests: `tests/sandbox/cli/program-heap-write-main.toit` (every writer aimed at program-heap bytes and string literals: refused, unchanged). Before this branch (branch proofs/read-only-theorem's survey): 11 primitives showed it at their write sites, 12 handed the heap back unchanged or held none, about 74 had only `grows` (no constraint on fields), the 11 ESBMC-only ones had no proof of it. |
| Remembered-set cards (for the generational collection of verified/gc, hosts, TOIT_SANDBOX_RUST_GC_GEN; the proofs since 2026-12-04, branch gc/generational-stage-e; since 2026-12-26 no derivation point consumes them: `entry::derive_scavenge` names a remembered-set clause only as a placeholder tied to no card byte (`entry::scav_cards_complete`), H-CARDS-U is assumed by nobody, and the minor collection's correctness, which needs it, is UNPROVED, section 2.8; [after gc/scavenger-fixes]) | per C++ primitive: after the call every object of the heap before it whose reference words changed has its header's card marked (NEW_SPACE_POINTERS at `(a >> CARD_SIZE_LOG_2) + remembered_set_bias_`, gc_metadata.h) and no card byte was cleared. VeriFast: `refs_kept` (writes no reference: every object keeps its words) for 89 rendered bodies; `card_table` in the requires and `marks_kept` + `carded` in the ensures for the 8 copy-on-write writers (byte_array_replace, put_uint_*, put_float_*, string_write_to_byte_array, byte_zap, blit: Object::mutable_byte_content's Instance::at_put verified with the real barrier body over the card bytes of `model/card_table.h`, tied to the published table by `published_card_address`); ESBMC `card:` groups (since 2026-12-04, branch gc/generational-stage-e2, also for the 10 other model-checker-only bodies: process_send, task_new, encode_error, timer.init/create/arm/delete, events.*, over snapshots of every object their jobs hand in; mutants card-task-new-running-store, card-encode-error-task-store; elsewhere implied by the ro_kept snapshots) and for task_transfer (the stacks it writes and the saved stack carded, card bytes arbitrary at entry; LP64, ILP32, ILP32-abi); 42 unreachable (Rust ports: the core's stores, stage D). Mutants: card-at-put-no-barrier, card-at-put-wrong-card, card-barrier-granularity, card-task-transfer-no-start-barrier, refs-kept-{integers,floats,blobs,arrays,system,finalizers}. Tally: CONTRACTS.toml `[prim_cards]`. No defect found | the hypothesis `covered` (every instance outside the program heap has its card byte in the published table: supplied by the caller like `heap`; review note in verified/cxx/annotated/README.md "The card clause": the table published once by GcMetadata::set_up over the heap range, every chunk admitted into it (jobs gc-host-pages, freertos-chunk-admission; lemma chunk_card), unbacked: objects lie in their heap's chunks (the heap bridge)); the consumer (until 2026-12-26 the derivation clause E7 of T1, `entry::derive_minor`; since then none: section 2.8; [after gc/scavenger-fixes]) |
| Retry rule (a primitive that ran out of memory, a GC, the retry: one completion) | the ported primitives (`prims::never_falls_back`, since 2026-12-26): a port that needs memory returns `NeedsGc` with the machine unchanged (`rust_primitive_r`'s ensures), the caller collects and runs the port again (`retry_rust_primitive_r`), so no C++ fallback runs. The Rust ports' own protocol (`retry_rust_primitive_r`) makes, like the C++ one, at most four calls with two collections between them (since branch core/prim-contracts; three calls before); the report of the failure comes after the fourth call (the C++ reports before it). The number of calls is reviewed and was traced once with a debugger, not proved (tests/sandbox/rust-prim-oom-retry-test.toit tests only the outcome: ALLOCATION_FAILED, and the process continues). The rest of this cell describes the state before 2026-12-26, when untrusted code reached the C++ bodies of all 150 primitives of the untrusted set then counted; its counts include primitives that are ported now, and for the primitives that are not ported it still holds: all 150: the 88 that can fail for want of memory proved to leave no visible effect when they do, 82 by VeriFast (`oom_clean`, `oom_unchanged`; the receive primitives task_receive_message, main_arguments and spawn_arguments since branch proofs/receive-retry: the message stays in the mailbox or the arguments slot, whole, its out-of-line blocks given back by the decoded objects, every object of the heap before the call unchanged), 6 by ESBMC jobs of the body on both widths (process_send, timer.init, timer.create, events.register_monitor_notifier, task_new, encode_error: the caller process and every object the primitive reaches unchanged after an out-of-memory result, nothing registered, sent or kept; branch proofs/retry-rules); the 62 that cannot (class (a)) proved never to return an out-of-memory error (branch proofs/never-oom; a textual check of their bodies before): 15 by VeriFast (`not_oom`, `not_oom_in` in the ensures, LP64 and ILP32, from which `not_oom_no_retry` derives `oom_error(prog, result) == false` with the loader-checked distinct error roots), 5 by ESBMC jobs of the body on both widths (timer.arm, timer.delete, events.read_state, events.unregister_monitor_notifier, task_transfer: `CXXV_NOT_OOM` after each call; task_transfer's transfer result is the marked task, no error root since the roots are strings, the image verifier's `roots_ok`), 42 unreachable (the C++ behind ports of `never_falls_back`) | 0 by a textual check only (62 before branch proofs/never-oom; the textual check stays as a cross-check), 0 by test only (3 before branch proofs/receive-retry), 0 by review; the ESBMC jobs' stubbed callees are contracts (each harness names its proof: the encoder's VeriFast proof, the allocator's contract, event-monitor code included as is; encode_error's trace traversal is proved read-only on the heap by 11 ESBMC jobs of its functions, both widths, branch proofs/receive-retry; format-1 traces, unreachable from untrusted processes, only for a 3-slot stack); the composition itself is the assumption `prim_retry` |
| The policy table | contract table checks it covers the same 150 primitives as the retry classification; since 2026-11-26 the core runs a primitive only where the verifier table of the policy allows it (proven) | `PrimitivePolicy::verifier_arities` lists the policy as intended (made by one function from `UNTRUSTED_CORE`, `UNTRUSTED_BITMAP` and the whole modules); index (m, i) names the C++ table's primitive at (m, i) (`PrimitivePolicy::at`, `build_partial_table`: an allowed entry is the VM's own); reviewed and tested |

### 2.5 Assumptions and trusted specifications

* `[[assumption]]` entries in `verified/CONTRACTS.toml`: 8 (checked
  2026-12-19; 6 before that day)
  (`gc_equiv_trans`, `stack_copy_equiv`, `prim_retry`, `gc_owns`, and for
  the opt-in proved collector (TOIT_SANDBOX_RUST_GC) `sandbox_gc_roots`
  (root completeness of the C++ root array) and `sandbox_gc_verdicts`
  (what the C++ does with the collector's results); since 2026-12-19, for
  host VMs built with the CMake options TOIT_SANDBOX_RUST_GC_SWEEP or
  TOIT_SANDBOX_RUST_GC_GEN only, `sandbox_gc_sweep_verdicts` (what the C++
  does with a FreeListRegion sweep's results) and
  `sandbox_gc_minor_verdicts` (what it does with a minor collection's
  results; both rewritten for the code of 2026-12-26, section 2.8, which
  also says where the minor one is known to be false, D1); 11 before branch
  ipc/prove-assumptions removed `two_pass_room` and the six `ipc_*`),
  each checked to be bodiless with exactly the listed contract; the gate
  fails on an unlisted bodiless lemma.
* Bridges: `stack`, `primitive`, `heap` (CONTRACTS.toml, "the remaining
  reviewed assumption of the seam"); not checked by a tool.
* Trusted VeriFast specifications (README, "What remains trusted in the
  C++"): libc `memcpy`/`memmove`/`memset`, libm (`fmod`, `sqrt`, `ceil`,
  `floor`, `trunc`, `round`; mostly `requires true; ensures true`),
  `localtime_r`, `mktime`, `strtod`, `snprintf` and Dragonbox, OS clocks
  and entropy, `bit_cast` instances, the 23 builtin class-id getters
  (checked against their slots by ESBMC on both widths), `classes_agree`,
  the allocator's contracts, the write barrier, the policy table, the
  mailbox and argument-slot model, 7 function bodies marked `trusted`.

### 2.6 Bounded checks and checks without a verdict

* Every ESBMC job is bounded (`--unwind` 2 to 65); structural fixtures
  are small (a few list nodes, a few table entries). They show the
  absence of bugs up to the bound, not in general.
* Four jobs have no verdict, all on LP64 (`known_noverdict` in
  `verified/cxx/annotated/model-check-jobs.sh`): `gc-compaction-overhang`,
  `gc-metadata-layout`, `free-list-selection` and, with the proved collector,
  `heap-quota-rust-external` (1.2) (the mutant
  `gc-sweep-chunk-uncounted` found its violation on LP64 on 2026-11-28,
  Boolector, 1456 s; new attempts with other solvers and decompositions
  for the first three: verified/cxx/annotated/README.md, "No verdict"). The
  results that cite them
  hold for 32-bit words only, which is the width of every device; on the
  64-bit host they are unchecked. Because `run.sh --slow` reports them
  as NOVERDICT, `check.sh --slow` cannot pass while they exist, and the
  default gate runs only the fast tier, so the slow-tier jobs are not
  rechecked on every change. The ILP32 slow tier on fbb327f0b
  (2026-11-28, `slow-tier.sh ILP32`, load 25-93): 26 jobs, 24 ok, 2 out of
  CPU time: `gc-scavenge-alias` now needs 2401 s of CPU time (165 s on
  2026-11-23; its timeout is now 9600 s) and `gc-compaction-overhang`
  (5760 s; 1429 s on 2026-11-23): both got much slower since their
  measurements, unnoticed because the slow tier is not in the regular gate.
* No verdict either: the mutant
  `install-image-classes-range`.
* Since 2026-11-28 a model-checker job's timeout is CPU time (a loaded
  machine slows the gate instead of making a job a no-verdict), and a job
  is in the fast tier only when its CPU time alone is at most a quarter of
  the fast timeout (150 of 600 s; `model-check-jobs.sh`). The gate still
  fails on any no-verdict of the tier it runs. The ILP32 slow tier runs as
  one command with a summary: `verified/cxx/annotated/slow-tier.sh`.

### 2.7 The specification

* **Is "not stuck" what a user cares about?** It is the absence of
  every undefined behaviour of the abstract machine, plus memory safety
  of the interpreter. It is the property a sandbox needs from its
  interpreter (no escape through the interpreter), not functional
  correctness of the program or of its library.
* **The spec matches the Toit language** only as far as the
  differential tests show (`verified/spec/tests`, the untrusted suite);
  a divergence would be a functional bug, not a hole, unless it lets a
  program reach a state the C++ treats differently.
* **Weak maps.** A collection may reset any weak-capable map and null
  values of its backing (a superset of the collector's behaviour); the
  claim holds for any such choice. The proved in-place collector
  (`verified/gc`, TOIT_SANDBOX_RUST_GC) nulls, in every collection, the
  values its marking did not reach (the C++ does so in its full
  collections), also in the arraylets of a large weak map's backing
  (`LargeArray_`, more than about 250 entries; since 2026-12-02, before it
  traced such a backing strongly, so that map kept its values: memory, not
  safety; gc/TRUSTED.md section 6).
* **Primitives are an oracle.** The theorem is "the interpreter is safe
  whatever the primitives do within their contract"; the contract says
  nothing about effects outside the heap. Since 2026-11-26 it keeps the
  read-only objects (`prim_heap_ok`); before, it kept classes and machine
  objects but not the contents of the program heap. The theorem's
  quantification over a PRIMITIVE's completions narrowed accordingly: a
  completion that changes a read-only object is no longer among them,
  which for a C++ primitive is an assumption (section 2.4).
* **The bridge to real memory** is `refines`, with the heap model
  (`heap_model_ok`, `view::word_val`, the layout facts) tied to the C++
  object layout by `verified/LAYOUT.toml` and `layout_check.cc` (run on
  host builds; compared without running for the three device
  configurations by section `layout-device`). That the C++ allocator and collector
  maintain the heap model is assumed (2.4). Separation from other
  processes' memory follows only from these assumptions: the abstract
  heap is per process, and the permissions the core gets are assumed to
  cover exactly that process' objects.

### 2.8 The proved collector: what is proved, assumed and UNPROVED (code of 4ba75b7be with gc/sweep-fl-proof and gc/scavenger-fixes)

The owner decided on 2026-12-19 that a trusted text goes into force after
an independent critical review instead of the owner's approval, and that parts not
fully proved are acceptable when each has a written proof plan and is
listed as UNPROVED. The texts that went into force that day for the minor,
sweeping and evacuating collections (T1 `entry::derive_minor`, aging,
split promotion, the combined modes, the evacuation extension, the tails
and bound-rule knobs) describe code that the commit of 2026-12-26
(ce4e03ced) removed, and they are not in force for any code. This section
states, for the code of 4ba75b7be with branches gc/sweep-fl-proof and gc/scavenger-fixes merged, what is proved (with the function whose
ensures, or the theorem, that states it), what is assumed (with what backs
it), what is only tested, and what is UNPROVED (each with its plan). The
sentences still tagged [after gc/scavenger-fixes] were written before that
branch was merged, are true for the merged code, and change when the
minor collection is proved to be a spec collection (U2).

**Which builds reach which collection.**

| Build | Collections of verified/gc reached | What is proved of them |
|---|---|---|
| Devices, Kconfig `TOIT_SANDBOX_RUST_GC` (default n), without `TOIT_SANDBOX_RUST_GC_EXPERIMENT` | the compacting full collection only (`toit_gc_collect_inplace`), for the untrusted heaps (with `TOIT_SANDBOX_RUST_GC_ALL` for every format-2 heap; a trusted heap rests on H-ROOTS-T, below); no minor and no sweeping collection is linked | functional: a spec collection (below) |
| Devices with `TOIT_SANDBOX_RUST_GC_EXPERIMENT` (default n; measurement only) | the compacting full collection only, as in the row above: the option links the minor and sweeping collections, but `sandbox_gc_mode` returns the compacting mode on every FreeRTOS build whatever the option (src/sandbox_gc.cc; reviewed), so they are never called; the Kconfig string `TOIT_SANDBOX_RUST_GC_EXPERIMENT_ENV` was removed by gc/scavenger-fixes. The linked minor and sweeping code is outside this section's scope; nothing is claimed for it | functional, as in the row above |
| Hosts, CMake `TOIT_SANDBOX_RUST_GC`, `TOIT_SANDBOX_GC=rust-inplace[-all]` | the compacting full collection | functional |
| Hosts, also CMake `TOIT_SANDBOX_RUST_GC_SWEEP`, `rust-sweep[-all]` | the FreeListRegion sweep (`toit_gc_collect_sweep`) or the compacting collection, as `TwoSpaceHeap::rust_sweep_decide` chooses | sweep: functional: a spec collection |
| Hosts, also CMake `TOIT_SANDBOX_RUST_GC_GEN`, `rust-inplace-minor[-all]` | the object-granular minor collection (`toit_gc_collect_minor`), with the compacting collection as the full one | minor: memory safety only [after gc/scavenger-fixes] |
| Hosts, both options, `rust-minor-sweep[-all]` | minor, sweep and compacting collections | as above |

Modes without `-all` collect the heaps of untrusted processes only. The
removed modes `rust-evacuate[-all]`, `rust-inplace-gen[-all]` and
`rust-minor-evacuate[-all]` and the CMake option
`TOIT_SANDBOX_RUST_GC_EVACUATE` no longer exist. The minor and sweeping
collections are host modes: they are not offered for devices, and they
must not be presented as proved collections or enabled for untrusted code
on a product build while the UNPROVED items U2 and U3 below are open
(for the sweep, whose U1 is done, its glue items U4, U6 and U7).

**What is proved, per collection** (Verus, both widths, `verified/gc/check.sh`;
`verified/THEOREMS.txt` lists the entry points):

* **Compacting full collection** (`entry::collect_inplace`): a spec
  collection. Its proof block obtains `icollect::collect_ip`'s
  `ip_collected` and `fin_done`, which `bridge::lemma_spec_collection_core_ip_w`
  turns into the core's `gc_steps` (verified/CONTRACTS.toml
  `gc_equiv_trans` (1)); its result keeps at most the pages it had
  (`tn == 0 || 1 <= tn <= nf`). Unchanged by the commit of 2026-12-26.
* **FreeListRegion sweep** (`entry::collect_sweep` calling
  `freelist::collect_sw_fl`): a spec collection. Every read and write is
  inside the permissions `entry::derive` hands over (Verus), every loop
  terminates and no arithmetic overflows (Verus, also with the hosts' crate
  features, `gc-host`, `gc32-host`), and no panic path is linked into its
  C entry built for riscv32imac and thumbv7m with the crate's default
  features (`verified/gc/check.sh` nopanic; the hosts that run it build
  with `HOST_FEATURES`, which nopanic does not link). `collect_sw_fl`'s ensures state `sweepst::sw_fl_done` (every survivor
  at its address with the words of the heap the trace's weak-map and
  finalizer passes leave, the weak-map and finalizer verdicts of
  `fin_done`, every page tiled up to its new top by survivors, one-word
  fillers and `FreeListRegion`s, and the recorded FreeRuns dead gaps of at
  least 8 words in (page, offset) order); `entry::collect_sweep`'s proof
  block obtains it, and `swbridge::lemma_sw_spec`, applying
  `bridge::lemma_spec_collection_core_ip_w`, turns it into the spec's
  collection (CONTRACTS.toml `gc_equiv_trans` (2)). The runs handed to the
  C++ are the first `run_cnt` recorded runs (`entry::run_out`, the same
  proof block). Its C++ side (the verdicts applied as for
  `sandbox_gc_verdicts`; the page list, the remapping of the FreeRuns to
  kept pages, the accounting) is reviewed and tested, not model-checked
  since 2026-12-26.
* **Object-granular minor collection** (`entry::collect_minor` calling
  `entry::collect_minor_derived` and `scav_run::scavenge_minor`): memory
  safety only, in the same sense, with the permissions
  `entry::derive_scavenge` hands over, plus the outcome facts
  below. `scavenge_minor`'s ensures state the shapes of the old-page
  tables, the FreeRuns (`runs_ok`) and the spare pages (`src_inv`),
  `old_used <= pw - 1`, that it returns `Refused` exactly when its
  capacity pre-check fails and then changes nothing, and, on `Done`, that
  every old card byte is 0; `collect_minor_derived`'s ensures state that on
  0 and RUST_MINOR_FULL nothing was changed (`minor_unchanged`) and on
  `Done` that the old tables were written and describe the pages and cards
  (`minor_done`); `entry::load_runs`'s ensures state the runs' bounds,
  their three FreeListRegion words and pairwise disjointness. Nothing
  states that every survivor is copied, that contents are preserved, that
  references are forwarded, or that weak-map and finalizer verdicts are
  right, nor that `Abort` is unreachable on a well-formed heap.
  `fin::fate_gen`, `fin::theorem_old_key_keep`, `fin::lemma_fate_gen_full`
  and `fin::lemma_fate_gen_frame` are proved but used by no executable code
  [after gc/scavenger-fixes].
* **Proofs that still verify but that no product path calls**:
  `sweepst::collect_sw` (its theorem `swbridge::lemma_sw_spec` now also
  covers the current sweep), `evst::collect_ev`
  with `evbridge`'s `lemma_ev_spec`, `gmin::minor_collect` with
  `gspec::theorem_minor_collection` and `gbridge::lemma_spec_minor`,
  `gentry::check_octx`, `grun::mark_running`, and the chain theorems of
  `gnext`, `gage`, `gpart` and `gmut`. They are theorems about code the VM
  no longer links into any collection; THEOREMS.txt part 2 lists their
  entry points as called by no verified code.

**What the verified core assumes after a collection.** The core resumes
after every collection on `gc_equiv_trans` (a collection is `gc_steps`)
and `heap_model_ok` on the new heap. For a compacting collection and a sweep that is proved, resting on the
rows below. For a minor collection it is UNPROVED and rests on tests
[after gc/scavenger-fixes]: if a reference were left pointing into a
young page that the glue then frees, the core would read and write freed
memory, which other processes reuse; no proof excludes it for this
collection. The tests are weaker than the commit of 2026-12-26 says:
the review of 2026-12-29 registered 244 sandbox tests (not 226) and, in
`rust-minor-sweep-all` with the verify mode, 241 passed; of the 3
failures one was flaky, one fails in the default mode too, and
`cli/large-array-chain-snapshot` timed out at 1800 s because the verify
mode then walked the whole heap at every minor collection (it passed in
11 s without the verify mode; since gc/scavenger-fixes the verify mode
skips the old pages unchanged since its last check, and the test passes in
8 to 17 s with it). The verify mode checks shapes and references
after a collection, not that every reachable object survived with its
contents.

| Item | What is assumed | Backing | UNPROVED part and its proof plan |
|---|---|---|---|
| `entry::derive` E1-E5 (full collections), untrusted heaps | the roots are complete, the heap is well formed between collections, the collector has exclusive access (gc/TRUSTED.md sections 5 and 10) | reviewed (as approved); tested: the verify mode (`TOIT_SANDBOX_GC_VERIFY=1`, hosts, `verify_pages`: after every collection the kept pages are tiled by objects up to their tops and every root and every reference slot of a kept object is an object start on a kept page; nothing is poisoned) | unchanged (as approved) |
| `entry::derive` E6 (a sweep's FreeRun output buffer; 2 of its 18 `assume_new`) | permission for `3 * runs_cap` words and the count word | the glue's `take(3 * 256)` sized in `rust_gc_words`, reviewed | the glue's tables are no longer model-checked (U4) |
| H-ROOTS-T (trusted heaps: the hosts' `-all` modes, the devices' Kconfig `TOIT_SANDBOX_RUST_GC_ALL`) | for a trusted heap: no C++ reference into the heap outside the enumerated roots, the program heap refers to no process object, the heap is well formed between collections, the collector has exclusive access | tested on hosts: the verify mode (devices: not tested); not argued beyond untrusted heaps | UNPROVED. Plan: an inventory of every C++ reference trusted code holds (like gc/TRUSTED.md section 5); a proof is large |
| `entry::derive_scavenge` S1-S5 (minor collection; 24 `assume_new`) | permissions, and the shapes of the young page table and the class table (`ctx_ok`, `ftab_ok`, `ctab_ok`, as in `derive`'s E1): the young pages, class and page tables, roots and nodes (initialized), old pages `0..no` with their card bytes and tables `otab`/`oused`/`cdtab` of length `ocap`, the FreeRun and tail I/O words, `nspares` spare pages with their card bytes; table lengths and address bounds; exclusive access. Implied, not written: all these regions are pairwise disjoint (separate tracked permissions) | the glue takes distinct chunks and distinct slices of its tables (reviewed); run-time checks in `entry::collect_minor`: `check_ftab` and the table capacities; in `entry::load_runs`, per FreeRun `page < no`, `len >= 8`, `off + len <=` the page's used words, the three words of a FreeListRegion of the run's length and no overlap with a run kept before (proved by its ensures; not that the run is free) | the C++ that builds these tables is not model-checked (U5) |
| Assumed by nobody (minor collection) | `derive_scavenge`'s postcondition names placeholders (`entry::scav_heap_model`) but ties none to the pages' words: it assumes about the heap's contents only that the handed-over runs are disjoint 3-word FreeListRegions of at least 8 words below their page's top and that root and node words into young pages point at distinct positions below the sentinel; no `heap_ok`, no tiling of the old pages, no remembered-set invariant (H-CARDS-U, H-CARDS-T), nothing saying the FreeRuns are dead space, nothing about root completeness (`entry::lemma_scav_placeholder_constrains_no_words_or_cards`: the placeholders hold for any old-page words and card bytes) | tested only: the verify mode checks the remembered set before every minor collection (`verify_minor_cards`) and the page tiling and references after it | UNPROVED; needed for the minor collection to be correct. Plan: U2 stage S1 [after gc/scavenger-fixes] |
| H-CARDS-U, H-CARDS-T (the remembered set) | (a) a store by the VM's C++ outside the verified core, or by a primitive, that puts a reference into an existing object marks its header's card; (b) a stack stops running only with its card marked; (c) no non-zero card byte of an old page becomes zero between collections | the primitives: `[prim_cards]` (section 2.4); the core's stores: `Heap::inv`'s `rs_held`, proved for every verified mutator; the VM's own stores reviewed for the code before 2026-12-26 (the store-path table, verified/gc/SMALLHEAPS.md 5.10, historical part); tested by `verify_minor_cards` | no derivation point consumes it since 2026-12-26 (U2 S1 restores a consumer; `entry::derive_scavenge` names it only as a placeholder tied to no card byte, `entry::scav_cards_complete`); a violation the minor collection cannot see leaves a dangling old slot (no abort); beyond that UNPROVED for the VM's stores and beyond the ESBMC jobs' bounds. Plan: VeriFast renderings of the 11 ESBMC primitives and of the store sites; medium |
| `sandbox_gc_verdicts`, the verdict half | what the C++ does with the finalizer verdicts | model-checked, bounded (`gc-nodes*`, LP64 and ILP32) | UNPROVED beyond the bounds |
| `sandbox_gc_verdicts`, the page half (**devices**) | `SandboxRustCollector::collect` and `TwoSpaceHeap::collect`: the page table in address order, the page list rebuilt from the result, sentinels, the spare page, the allocation window, freeing, the counters | reviewed; tested (verify mode, hosts). Its jobs `gc-rebuild`, `-empty`, `-two` were removed on 2026-12-26 and the function was rewritten | UNCHECKED: U4 |
| `sandbox_gc_sweep_verdicts` | what the C++ does with a sweep's results: the kept pages, the spare page, freeing, mark bits, window, waste, the FreeRuns recorded for the minor collection | reviewed; tested (sweep-test, sweep-refusal-test, minor-test in `rust-minor-sweep-all`, verify mode). Its jobs `gc-rebuild-sweep*` were removed | UNCHECKED: U4 |
| `sandbox_gc_minor_verdicts` | what the C++ does with a minor collection's results, and on its fallback | reviewed; tested (minor-test, verify mode). Its jobs `gen-glue-*` were removed. On its fallback (RUST_MINOR_FULL or 0) the heap is unchanged (proved: `entry::collect_minor_derived`'s ensures, `minor_unchanged`, resting on `scav_run::scavenge_minor`'s `Refused` clause; the spares hold nothing and are freed), and a full collection runs; on RUST_MINOR_ABORT the VM stops (FATAL) without using the heap | UNCHECKED: U5 |
| The policy obligation ("full collection owed", `rust_gen_full_next_`) | `copying_allocate_slow` sets it whenever it places an object in an old page's tail or a page is refused; only `rust_gen_after_full`, after a full collection that ran, clears it; a minor collection runs only when it is clear (`rust_gen_minor_allowed`) | the setting model-checked, bounded (`heap-quota-rust-gen-grow` at LP64, ILP32, ILP32-4k, ILP32-esp32, with its mutants); the clearing and the persistence reviewed (the jobs `gen-glue-skipped` and `gen-glue-full` were removed) | UNPROVED: the clearing and the persistence. Plan: a model-checker job over `TwoSpaceHeap::collect` with the collections stubbed; medium |
| Allocation after a sweep, and the FreeRuns | nothing is allocated below a kept top; no object is allocated inside a recorded FreeRun before the next minor collection reads it | reviewed: `copying_allocate_slow` never allocates from a FreeRun (it allocates above `rust_tail_top_`, in a fresh page, or in the last old page's tail, which sets `rust_gen_full_next_`; the next full collection replaces the FreeRun list, `rust_gen_after_full`); only `scav_run::scavenge_minor` consumes FreeRuns. That a run is free when the sweep emits it is proved (`freelist::runs_swept` in `collect_sw_fl`'s ensures `sweepst::sw_fl_done`; `sweepst::lemma_sw_fl_old` restates it for a following minor collection, whose entry does not require it yet); its remapping to the kept pages (`rust_gen_after_full`) is reviewed (U7). The jobs `heap-quota-swept-*` were removed | UNCHECKED: U6; D4 |
| The handover after a full collection (`rust_gen_after_full`, `rust-*-minor*` modes) | the kept pages become the old pages in table order with their tops, cards cleared, and the sweep's FreeRuns mapped to the kept pages' indices | reviewed; tested (minor-test). `harness/gen_sweep_glue.cc` is still in the tree but no job runs it (its script `mc-mutants/gen-sweep.sh` and the `gc-rebuild-gen-*` jobs were removed) | UNCHECKED: U7 |
| `Heap::set_word` (verified core) | its `external_body` contract: the store and the card mark, nothing else changes | the body (one store, one card byte) reviewed; that its ensures imply `Heap::inv`'s remembered-set clause proved (`view::lemma_set_word_rs`); only the checked loop calls it (trusted programs, `TOIT_TRUSTED_CHECKED_LOOP`, hosts; not built on devices) | UNPROVED: that `obj` and `v` are values of the model rests on the checked loop's operand-stack integrity (reviewed, ASan runs). Plan: verifying the checked loop; large |
| The sweep policy (`TwoSpaceHeap::rust_sweep_decide`; policy only, no trusted text) | a try-hard collection, a suspended owner, a refusal reason (floor, no page, out of memory, system refusal, below the growth mark) or the quota's last page gives a compaction; otherwise heaps below `TOIT_SANDBOX_GC_SWEEP_MIN_KB` (default 128 KB) and heaps whose waste is at least the larger of one page and an eighth of the kept pages are compacted, the others swept | reviewed. The policy's jobs (`gc-sweep-tails`, the policy groups of `gc-rebuild-sweep*`) were removed; the measurements of SWEEP.md 6.1 are of the removed sweep | none for the sandbox guarantee (a policy choice changes which proved or unproved collection runs, not what a collection does) |
| Device policy knobs | none: the 18 Kconfig options `TOIT_SANDBOX_RUST_GC_*` that nothing read since 2026-12-26 (among them `SOFT_KB`, `SPARE_PAGE`, `REUSE_TAIL`, `CROSS_MS`, `ALL_CROSS_MS`, `TRUSTED_*`) were removed by gc/scavenger-fixes; devices run with the defaults in `src/sandbox_gc.cc` | not an assumption | none (policy) |
| The collections handed to a scheduler thread (`Scheduler::gc_on_scheduler_thread`, `serve_gc_request`, the scheduler loop's new branch; all builds, common code) | a thread that is no scheduler thread (a driver's task, a foreign thread) hands its collection to a scheduler thread and waits; it never collects on its own stack once a scheduler thread has started (on hosts before the first one starts it collects in place); `toit_gc` without timed-wait resources and every call once the VM exits get no collection (`gc_on_scheduler_thread` returns false; `toit_gc` returns TOIT_OK); a call made while a collection of every process holds the barrier (also a served one) waits for that one to finish; every requester returns within 3 s on the monotonic clock (1 s while its request is untaken), and at once at exit (terminate_execution, a scheduler thread leaving its loop); true only after a collection finished that started after its request (or, for a call made while a collection held the barrier, that one) and that held the barrier itself or waited for one that held it since the serve began; at most one requested collection at a time; a request is withdrawn with its last untaken waiter, so no thread starts a collection nobody waits for (a started one finishes even if its waiters gave up); no lock a requester holds is taken in the collection | the collection itself is the one the requester ran before (`Scheduler::gc(null, true, true)`, its targets suspended by `claim_gc_target`, each under its heap's lock: no trusted text changes); `gc()`'s part of the protocol (it reports whether it held the barrier and counts the collection when it releases it) model-checked in `scheduler-gc-scan`; the protocol independently reviewed (opentoit-sandbox-artifacts/review-gc-handoff), its defects A2-A5, B3, B4 fixed, and the fixes independently reviewed (opentoit-sandbox-artifacts/review-gc-handoff-fix); model-checked over the real steps (`scheduler-gc-handoff`, `scheduler-gc-handoff-steps`: LP64, ILP32, ILP32-abi; `scheduler-gc-handoff-second`: LP64; `start_gc_hand_off`, `continue_gc_hand_off`, `serve_gc_request`, a turn of the scheduler loop, `terminate_execution`; up to two requesters and two scheduler threads, a third party taking and releasing the barrier, exit, both timeouts, at most one spurious wake-up per run (more are equivalent: the deadlines are absolute and the steps change nothing until a give-up; the ESP32's condition variable has none; review), counters anywhere in their 32-bit range; condition variables precise: a waiter wakes on a signal sent after it began, at its deadline or on that spurious wake-up), properties: the review's invariants I2-I4, I6, the lock (P1), the result (P5, B3, also for the serving thread's wait), the bounds (P7, G), no lost wake-up (L: a requester woken by its deadline finds nothing finished; the serving thread waits only while a collection holds the barrier), exit (E: waiters are signalled and none waits again; P9), no unrequested collection (U); a mutant for every condition, wait and signal of the hand-off in the four functions, each killed by a named property (or equivalent, listed), among them mutants that put back A2, A3 and A4; bounded: a serve with two steps before and after it and two during its collection and its wait (scheduler-gc-handoff), eight steps without a serve (scheduler-gc-handoff-steps), two serves on one scheduler thread with a step around each and two during each wait (scheduler-gc-handoff-second, LP64); larger bounds in the slow tier, LP64 only (2026-12-23, 0 of 711 properties failed each): one serve with three steps before and after it and three during its collection and its wait (scheduler-gc-handoff-long), two serves with two scheduler threads (scheduler-gc-handoff-two); also the loop's end wakes the waiters in `scheduler-worker-handoff`; tested (`external-gc-hand-off-toit-run`, `external-foreign-thread-toit-run`, `condition-wait-clock-test`); device soaks, DEVICE-GEN.md section 58 (on the hand-off before these fixes, e6bb5f500 and earlier; not repeated since: the A2 wait, the exit path and the strict ticket have run on no device) | BOUNDED MODEL CHECK (the bounds in the evidence column; a request posted during a serve is served by a second serve only with one scheduler thread (`-second`); with two, only in the slow `-two` job); the glue around the steps (`gc_on_scheduler_thread`'s wait loop) is pinned by run.sh's extraction (a change fails the job), not checked; the wait itself (`OS::wait_us`) trusted (on the monotonic clock since this branch: Linux tested by `condition-wait-clock-test`; Windows only cross-compiled, macOS not built; the ESP32's esp_timer was monotonic already). UNPROVED, plan in DEVICE-GEN.md section 59 (2): lock reachability (the deadlock argument): every `Locker` reachable from `Scheduler::gc` listed from the stack study's call graph and checked against an allow-list in a script, half a day. Plan (3) is replaced by the hand-off jobs (they run the loop's branch with a request pending). UNMEASURED: how often a served collection gives up on a device (B1: the 1 s preemption wait of `gc()`; the heartbeat's `[gc-hand-off]` line counts give-ups and preemption timeouts); the fixes on a device (no soak since them) |

**Known defects** (found by the review of 2026-12-29; their state since
branch `gc/scavenger-fixes`):

* **D1. The minor collection's fallback from `OutOfOldSpace` corrupted the
  heap (code of 4ba75b7be).** Fixed. `scav_run::scavenge_minor` returns
  `Refused` exactly when its capacity pre-check (`minor_capacity_ok`)
  fails, before its first write, and then changes nothing (proved); after
  the pre-check its allocator cannot run out of room (proved: `old_alloc`
  returns no `Option`). At the entry, `entry::collect_minor_derived`'s
  ensures state that on 0 and RUST_MINOR_FULL every page word, card byte,
  root, node word, table entry and run-table word is unchanged
  (`minor_unchanged`). With the glue's reservation (2 nf spares) the
  pre-check always passes, so the product never refuses. The review's
  reproducer is the regression test `verified/gc/tests/scav_fixes.rs`
  (`d1_too_few_spares_is_refused_and_changes_nothing`, and at the entry
  `entry_refused_minor_is_full_and_changes_nothing`).
* **D2. Decoding failures were skipped silently.** Turned into aborts
  (RUST_MINOR_ABORT; the glue stops the VM with FATAL): a decode failure, a
  bad free region, or the copy budget or the drain's fuel used up with work
  left. A successful drain is proved to have scanned the whole spare chain
  (`scav_drain`'s ensures `chain_done`). That a well-formed heap never
  aborts is not proved (U2 stage S2: decoder totality, fuel sufficiency).
* **D3. Wrong finalizer verdicts could free external memory.** An active
  VM-finalizer key that is not a byte array or string, a forwarded key
  whose copy is not on an old page, a key on neither the young nor the old
  pages and a key that is not a heap reference now abort instead of getting
  a verdict. That an unpromoted young key is unreachable is not proved (it
  needs root completeness and the remembered set: U2 stage S4).
* **D4. FreeRuns are trusted to be free.** `entry::load_runs` keeps only
  the runs on an old page `< no`, at least 8 words long, below the page's
  top, whose three words are a FreeListRegion of the run's length, and that
  overlap no run kept before; all of this is proved (its ensures:
  `runs_ok`, `runs_regions`, `runs_disjoint`). That a run's interior is
  dead is not checked: it rests on the sweep (proved), the remap in
  `rust_gen_after_full` (reviewed; it keeps a run only in order and with
  its three words intact) and no write into a run before the minor
  collection that uses it (reviewed; the glue checks only the current
  allocation top against the recorded tops), as in the row "Allocation
  after a sweep"; for runs one minor collection passes to the next, on
  nothing proved.
* **D5. The cards are those of headers, and nobody assumes the
  remembered set.** Open. `scav_old_page` tests the card of an object's
  start only; that matches the barrier
  (`GcMetadata::insert_into_remembered_set` marks the header's card) if
  every writer uses it, which is H-CARDS. `derive_scavenge` names it only
  as a placeholder over a model tied to no card byte
  (`entry::scav_cards_complete`); it is checked only in the verify mode. A
  violation the scavenger cannot see leaves a dangling old slot (no
  abort).

**What is UNPROVED or UNCHECKED, each with its plan:**

* **U1. Done** on gc/sweep-fl-proof (917af052d): the plan's (1) to (3) as written (`sw_fl_done`; `lemma_sw_spec` generalised to `sw_done || sw_fl_done` instead of a new lemma; `collect_sweep`'s proof block).
* **U2. The minor collection is not proved to be a spec collection**
  [after gc/scavenger-fixes]. Plan (large; the review of 2026-12-29
  estimates six to ten weeks, S3 alone three to four), in stages: S1 `derive_scavenge`
  ensures a generational heap model with `heap_ok`, the old pages
  `rtiled`, the FreeRuns as dead regions, the young pages `from_ok` and
  the remembered-set invariant `rs_ok` (as `derive_minor`, removed on 2026-12-26,
  did in its E7), with
  the texts for H-CARDS and the old tables (E6) re-instated and the glue
  that builds the tables model-checked again (U5); S2 under `heap_ok`,
  `decode_obj_checked` succeeds on every object start and free regions
  parse, which makes D2's paths unreachable; S3 the Cheney invariant with
  a ghost forwarding map (copies equal to the originals modulo forwarded
  references, scanned segments black, the rest grey, the to-space still
  `rtiled`, termination by the count of grey words instead of fuel); S4
  roots and dirty cards complete, so that after the drain no reachable
  object refers to a young page; S5 the weak-map passes against
  `hide_ok`/`weak_ok` and `scav_fin_pass` against `fin::fate_gen` (using
  `theorem_old_key_keep`); S6 postconditions from which
  `gbridge::lemma_spec_minor` / `gspec::theorem_minor_collection` apply;
  S7 the fallback (U3).
* **U3. Partly done** on gc/scavenger-fixes: D1's fallback is proved to
  change nothing (`scav_run::scavenge_minor`'s `Refused` clause; at the
  entry `entry::collect_minor_derived`'s `minor_unchanged`); D2's and D3's
  paths abort instead (RUST_MINOR_ABORT, FATAL, possibly after writes).
  Open: proving that a well-formed heap never aborts (U2 stage S2).
* **U4. The full collection's page half and the sweep's glue are no
  longer model-checked** (`SandboxRustCollector::collect`,
  `TwoSpaceHeap::collect`; on devices too). Plan: port
  `verified/cxx/harness/gc_rebuild.cc` and `mc-mutants/gc-rebuild.sh`,
  removed on 2026-12-26 (`git show b94da5f3e:...`), to the rewritten function, with the groups
  of the compacting branch (LP64, ILP32, the ESP32 configuration and the
  devices' struct layout, which restores the device coverage records) and
  of the sweep branch; medium. Beyond the bounds: VeriFast renderings with
  loop invariants.
* **U5. The minor collection's glue is not model-checked**
  (`SandboxRustCollector::collect_minor`: the young table sort, the old
  tables, the spare reserve and its admission, `rust_gen_fresh_page`, the
  card clearing, the fallback path). Plan: port the groups of
  `harness/gen_glue.cc`, removed on 2026-12-26 (`gen-glue-young-table`, `-old-tables`, `-cards`,
  `-reserve`, `-fresh`, `-full`) to `collect_minor`, with the call stubbed
  by `entry::collect_minor`'s ensures; medium.
* **U6. Allocation after a sweep and the FreeRuns** (D4). Plan: port
  `harness/heap_quota_swept.cc`, removed on 2026-12-26 ("nothing is allocated below a
  kept top") to the current `copying_allocate_slow`, adding the property
  that no allocation lands in a recorded FreeRun; small to medium.
* **U7. The handover after a full collection in the generational modes**
  (`rust_gen_after_full`). Plan: a job for the orphaned
  `harness/gen_sweep_glue.cc`, adapted to the FreeRun mapping, and the
  `gc-rebuild-gen-*` handover group, removed on 2026-12-26; medium.
* **U8. The writers of "old objects do not change size in place" are
  gated, not proved** (needed by U2 S1): the gate `size-writers`
  (`verified/cxx/annotated/size-writer-check.sh`, table `size-writers.txt`)
  lists every C++ writer, by name, of a header word, a length, a stack's
  top and a one-word filler's header, each with its reviewed reason; it
  does not see raw stores. Plan: none beyond the gate.
* **U9. The slow tier is not in the gate.** Of the proved collector's
  glue jobs the slow tier holds `heap-quota-rust-external` (four 32-bit
  configurations; LP64 is a known no-verdict),
  `heap-quota-rust-failed-external-charge`, and `gc-nodes-array`,
  `-array-fill`, `-array-count`, `gc-nodes-wide` and `-wide-keep`; this
  review did not find a verdict of them on the code of 4ba75b7be. Plan: a slow-tier run on
  each line's head before a release; a failure reopens the clause it
  backs.
* **U10. The device streams' C++ outside the proved collector** (all
  builds): that no lock a requester holds is reachable from
  `Scheduler::gc`, and the retry loops on which "every refusal follows a
  try-hard compaction" rests (reviewed and tested, not model-checked).
  Plans: verified/gc/DEVICE-GEN.md (historical; its plans still apply) sections 59 (a lock-reachability script
  over the stack study's call graph, half a day) and 67 (a model-checker
  job of the retry loop, 2-3 days).
* **U11. The heap bound (clause 10) with a minor collection.** H-GC-R
  states that a collection keeps a subset of the heap's pages; a minor
  collection (hosts, TOIT_SANDBOX_RUST_GC_GEN) takes up to min(2 nf, 64)
  spare pages before the call, admitted together against
  `TwoSpaceHeap::max_external_allocation` (the quota and the floor's
  room), and keeps the used ones. That the bound and the floor hold
  across a minor collection is reviewed only (no `heap-quota-rust-*` or
  `heap-quota-floor-*` job runs `collect_minor`). Plan: state the minor
  collection's contract (the page list becomes the old pages, the used
  spares and at most one young page; the spares are admitted against the
  room before any is taken) as a variant of H-GC-R, and add a
  `heap-quota-rust-gen-minor` job over the admission and that contract,
  with mutants; small to medium.

## 3. What the claim does not cover

* **Availability.** A run may end in out of memory, stack overflow or
  the run loop's implementation limit; the scheduler may kill a process
  after its run-time limit. The run loop is not proved to terminate
  (preemption is the C++ scheduler's; clause 8 bounds the instructions
  between repeat points, not the time to a return, and an accepted
  program could spin on LOOP_REPEAT without one until branch
  fix/loop-preemption: section 7, item 12). Denial of service of the system,
  of other containers or of services is mitigated by quotas and the heap
  floor, not proved; known gaps are listed in docs/sandbox-policy.md
  (console flood, mailbox quota scope, a flood of the system process
  holding up its RPCs, a manager's stop included, native allocations not
  charged but bounded: the inventory in 1.2, heap jobs,
  the system process restarting the device on some of its own
  allocation failures (one of them, and the end of a trusted provider,
  caused by one small message of a sandbox: many references to one map,
  decoded into a one-page new space), console output that escapes the
  budget (a sandbox's trace laundered through a trusted client,
  "unhandled system message" lines), the experimental network
  provider's uncharged work, no watchdog on the classic ESP32).
* **Side channels.** Timing, allocation and counting channels are not
  addressed (docs/sandbox-policy.md lists them as accepted).
* **Confidentiality and integrity between processes** as a theorem
  (noninterference). Integrity follows from memory safety only under the
  assumptions of section 2. Confidentiality does not follow from them:
  **not proved: that a primitive that returns a new string has written
  every byte it means to write.** Since 2026-12-26 the allocator zeroes a
  new string's content bytes (`ObjectHeap::allocate_internal_string`, the
  external path of `Process::allocate_string`; reviewed; the model-checker
  mutants `internal-string-allocation-unzeroed` and
  `process-blob-allocation-string-unzeroed` are recorded killed in
  verified/cxx/annotated/mutant-ledger.tsv), so a primitive that skips a
  byte shows a zero, not another owner's bytes. No contract of a C++
  string-producing primitive states its content: one that wrote a wrong
  or no byte would verify. The contracts of the Rust ports state every
  byte of the new string or byte array for `int64_to_string`,
  `uint64_to_string`, `printf_style_int64_to_string`,
  `smi_to_string_base_10`, `string_add`, `string_slice`, `concat_strings`,
  `string_from_rune`, `byte_array_convert_to_string`, `utf_16_to_string`,
  `byte_array_new` and `string_to_utf_16` (`core_contract`:
  `prim_core_format`, `prim_core_string`, `prim_core_misc`,
  `prim_core_utf`).
  A byte array that the C++ makes around an existing buffer (a received
  message's adopted external blocks, the config bytes, a device's) holds
  what that buffer holds, by design. (Arrays, instances and the byte
  arrays of `Process::allocate_byte_array` are filled when they are
  allocated.)
* **What primitives and services do**: their correctness, their effects
  on devices, files, network, other processes.
* **Trusted code**: the system process and trusted containers are not
  verified and run with full privilege.
* **Hardware faults** (bit flips, glitching, power), and attacks on the
  flash outside the image.
* **Builds without the verified core** (firmware built without
  `TOIT_VERIFIED_CORE`, host builds where cargo was missing: they build
  without the core with a warning) run no untrusted program, so there is
  nothing for the claim to cover: they refuse every untrusted container,
  format 1 with `FORMAT_2_REQUIRED` and format 2 because they can neither
  verify nor run it. No build runs an untrusted format-1 program: install,
  spawn and launch refuse it with `FORMAT_2_REQUIRED`. (The flag
  `-Xuntrusted_format1` and the variable `TOIT_UNTRUSTED_FORMAT1=1`, which
  ran such programs on the unverified C++ interpreter, were removed; the
  negative tests are `tests/sandbox/cli/format1-*-snapshot` and
  `tests/sandbox/boot-refused-test.toit`.)
* **Functional correctness** of the program's execution with respect to
  the Toit language.

## 4. Public wording at three strengths

How others word such claims (from the cited papers; paraphrased, not
quoted): seL4 (Klein et al., SOSP 2009; Klein et al., ACM TOCS 2014)
states functional correctness of the C code against an abstract
specification and lists as assumptions the compiler (later removed for
ARM by translation validation, Sewell, Myreen, Klein, PLDI 2013), the
assembly and boot code, cache and TLB management, and the hardware; its
information-flow proof (Murray et al., IEEE S&P 2013) excludes timing
channels explicitly. CompCert (Leroy, CACM 2009) proves semantic
preservation for source programs without undefined behaviour and names
the unverified parts (front-end preprocessing, assembler, linker; Coq's
extraction and the OCaml compiler); Yang et al. (PLDI 2011) found bugs
only in its unverified parts. CakeML (Tan et al., JFP 2019) allows the
compiled program to stop early with out of memory, and models foreign
calls as an oracle, as our primitives are. vWasm (Bosamiya, Lim, Parno,
USENIX Security 2022) proves a safety property, not functional
correctness: compiled code cannot access memory outside its sandbox;
its TCB includes F* and the assembler. Verified bytecode verifiers
(Klein and Nipkow, TCS 2003) state "well-typed programs do not go wrong"
against a defensive VM model. The common pattern: name the property,
name the model it is relative to, list every assumption.

**(i) Today.**

> Untrusted Toit programs in bytecode format 2 are checked at install
> time by a verifier whose soundness is machine-checked in Verus. For
> every program it accepts, it is machine-checked that the Rust
> interpreter only performs steps of the formal bytecode semantics, that
> no step is undefined (no type confusion, out-of-bounds access, forged
> reference, invalid jump, or bytecode write to read-only program data),
> and that
> the interpreter's own memory accesses are in bounds, for 32- and
> 64-bit words. This holds under stated contracts of the C++ runtime it
> calls (garbage collector, allocator, scheduler, the program loader's
> verdict record and initial state, and the
> C++ primitives), which are proved only in part, and assumes the proof
> tools, compilers, operating system and hardware, and the firmware's
> own trusted programs. It is also machine-checked that the program can
> call only the primitives its policy allows (relative to the policy's
> table, which the firmware computes from the policy). Its memory,
> message and time quotas are enforced and tested but not proved.
> Availability, confidentiality between processes and side channels are
> not covered.

**(ii) After the finite list of section 5: items 1 to 10, 12 and 13.**

> ... it is machine-checked that the interpreter only performs steps of
> the formal bytecode semantics, that no step is undefined, that its
> memory accesses are in bounds, and that the program can call only the
> primitives of its policy, each of which is proved against its contract
> for the program's heap. The remaining assumptions are the contracts of
> the garbage collector, the allocator and the scheduler's resumption of
> a process, the firmware's own trusted programs, the proof tools (Verus,
> Z3, VeriFast), the compilers (rustc and the Xtensa fork, GCC), ESP-IDF
> and the hardware. Quotas are enforced and tested; availability and side channels are not covered.

**(iii) Aspirational.**

> For every program the verifier accepts, the device's execution of it is
> a run of the formal semantics, and the program's effects are confined
> to its own memory and to the primitives and services of its policy,
> whose effects are specified and proved; the trusted base is the proof
> tools, the compilers and the hardware.

That needs the collector and allocator in verified Rust (item 11), the
loader conversion proved (item 9, done but for the verdict record and the
initial state), a confinement statement that includes
the policy and the primitives' effects outside the heap, resource bounds
as theorems, and an ESP-IDF boundary that is either specified or
accepted by name. Noninterference between processes and timing would be
further steps beyond (iii).

## 5. Roadmap

Ordered by how much weaker the claim is than it could be, relative to
the effort. Sizes: small (hours to a day), days, weeks.

| # | Item | Buys in the wording | Size | Depends on | Kind |
|---|---|---|---|---|---|
| 1 | Done: `-Xuntrusted_format1` / `TOIT_UNTRUSTED_FORMAT1` removed from every build (untrusted format-1 programs are refused at install, spawn and launch); a build without the core refuses every untrusted program (it still builds, with a warning, when cargo is missing) | drops "unless configured otherwise" | small | – | code removal |
| 2 | Decide whether the verified core is the default for device firmware (`TOIT_VERIFIED_CORE`) | the claim applies to the shipped firmware, not a variant | small (decision), size issue on classic ESP32 | none | decision |
| 3 | ~~Check the allowed primitive set in the verifier~~ **Done 2026-11-26** (branch verifier/single-pass): `accepts` checks every PRIMITIVE against the policy's table (allowed with the arity, denied or absent: programs contain denied calls by design, so they are completed with PERMISSION_DENIED or PRIMITIVE_LOOKUP_FAILED by the core, not rejected); the core runs a primitive only where the table allows it (`prim_allowed` required by `gc_call_primitive` and `prims::call`) | "can call only the primitives of its policy" is a theorem; the `core_arities` trust is gone (replaced by `policy_rel`: the core gets the table the verdict was computed with) | days | new epoch | proof, verifier change |
| 4 | ~~Strengthen `prim_heap_ok`: read-only objects and the `ro` flag unchanged~~ **Done 2026-11-26** (branch prims/trust-round): `prim_heap_ok` keeps every read-only object and every `ro` flag; the Rust ports are proved against it, for the C++ primitives it is part of the assumed contract (section 2.4); hardening tests of the refusal. **Run-level theorem done 2026-11-29** (branch proofs/read-only-theorem): `theorem_process_program_heap` (clause 7), a separate proof layer (`verified/core/src/readonly.rs`: the invariant "the heap starts with the program heap, unchanged" over `reaches`, a lemma per transition kind, collections included); no change to `refines`, `loaded`, the spec or executable code, no new epoch | "never modifies read-only program data" holds over whole runs for primitives within their contract (Rust ports proved; C++ primitives proved for the objects since branch proofs/prims-read-only and for the bytes of read-only blobs since branch proofs/ro-bytes, item 4a) | small | new epoch (taken on the branch) | spec change |
| 4a | Narrow the read-only contract. (a) **Done for the objects 2026-11-29** (branch proofs/prims-read-only): `ro_kept` in the VeriFast contract of every rendered C++ primitive (97), `CXXV_RO_KEPT` in the ESBMC jobs of the other 11 reachable ones, a machine-checked tally (CONTRACTS.toml `[prim_readonly]`); **the bytes done 2026-11-30** (branch proofs/ro-bytes): the heap predicate holds the program heap's strings and byte arrays at half (`body_share`), so no rendered C++ primitive can write their bytes (97), the ESBMC jobs compare them (11), mutants `ro-bytes-*`, tally column `bytes`; open: the seam `gc_call_primitive` as for the whole contract, and the allocators' contracts (V2); section 2.4. (b) Add "new objects are not read-only" to `prim_heap_ok` (and so to `heap_extended`), true of every C++ and Rust allocation (they allocate outside the program heap), so that the theorem can say every read-only object is a program-heap object | (a) narrowed "C++ primitives assumed" in clause 7 to the seam and the allocators' contracts; (b) "no read-only object refers to a mutable one" for all objects, not only the program heap's | (a) done; (b) small | (b) re-proving the 106 ports' allocations | (a) proof engineering; (b) spec change, new epoch |
| 5 | ~~Export what `step_post` already proves into `run_post`: a run never stops on a spec-stuck state, only on the resource limit~~ **Done 2026-11-26** (branch prims/trust-round): `run_loop` returns a ghost `RunEnd` (an exit of a step, or the reason of its one stuck report) and `run_post` says a stuck report is `stuck::LIMIT`, or `stuck::FATAL` before the first instruction for a program heap whose address range wraps (`stop_ok`); what remains is that wrap check, which the C++ loader's allocation never triggers | the theorem says the defensive checks never fire, not only that every reported state is fine | small | `run_loop` change | proof |
| 6 | ~~The reachable contract-only fallbacks~~ (10; 2 since branch prims/trust-round: eight ports made total; **0 since branch proofs/primitive-leftovers**, 2026-11-29: `number_to_integer` and `smi_multiply` VeriFast-proved, each with its one conversion, which VeriFast cannot express (floating point; `__builtin_mul_overflow`), split into a function whose contract an ESBMC job proved against the body for every input, both widths: `prims/checked_conversions.render`, `checked-by`; that rendering was deleted on 2026-12-26: both primitives are ported and never fall back, `number_to_integer` with a `core_contract` case, `smi_multiply` as an integer binop), the test-only retry rules (**0 since branch proofs/receive-retry**, which proved the 3 receive primitives with VeriFast; 9 before branch proofs/primitive-leftovers, 7 before branch proofs/retry-rules, which proved process_send, timer.init, timer.create and events.register_monitor_notifier by ESBMC jobs of their bodies; the 2 review-only rules, task_new and encode_error, likewise: 0 left), the textually classified "cannot fail for want of memory" primitives (**0 since branch proofs/never-oom**, 2026-11-30: 62 before; 15 VeriFast-proved `not_oom`, 5 by ESBMC jobs, 42 unreachable; contract_check.toit takes the class from the proofs and fails on a primitive with none) | "every primitive an untrusted program can reach is proved against its contract" | days to weeks | none | proof, or code removal (port to Rust, or make the fallback unreachable) |
| 6a | ~~Make the epoch's inputs the whole contract the core assumes~~ **Done 2026-11-26**: `abs.rs`, `exec.rs`, `view.rs`, `layout.rs`, `src/interpreter_v2.cc` and `src/primitive_policy.*` are inputs; **coverage audit 2026-11-28** (branch gate/hardening): `src/top.h`, `src/entry_points.h`, `src/objects_inline.h` added, every other header of the C++ inputs' include closure reviewed with its reason in verified/verification-epoch.cmake, checked against the closure by the epoch self-test (new epoch f27c03c6, 5b1bb88e after the merge of a598374dc) | "a verdict is used only by the checks and contract that computed it" without a manual step | small | one epoch change | gate |
| 6b | ~~Run the layout check on device builds~~ **Done 2026-11-28** (branch gate/hardening): section `layout-device` compares the core's layout table built by each device's Rust toolchain with the C++ compiled by the firmware's GCC and flags, without hardware (ESP32, ESP32-S3, ESP32-C6: all 398 values and 186 arities agree, equal to i686) | removes "device layout from the i686 check" | days | device toolchains in the gate | gate |
| 7 | ~~Run the Xtensa code-generation check in the gate; record its rules in TRUSTED.md~~ **Done 2026-11-28** (branch gate/hardening): section `xtensa-codegen`, every default firmware configuration of both chips, toolchain pinned, a self-test per rule; it had checked a library built without the firmware's rustflags | the Xtensa compiler item from "checked once" to "checked on every change" | small | toolchain in the gate machine | gate |
| 8 | ~~Close the install-time checks~~ **Done 2026-11-28** (branch loader/proved, format note 24): the layout check is the proven `image::x_layout` (Verus, both widths), run by the C++ before it reads an image and by the verifier and the core on the bytes they read; the builtin roots are checked by the proven `image::roots_ok`; the C++ `image_layout_error` and `builtin_roots_error` and the ESBMC job `install-image-layout` (and its `known_noverdict` entry) are deleted. `builtin_classes_error` stays (VeriFast) | "the install-time checks are proved" without word-size qualification | days | none | proof (no format change was needed) |
| 9 | ~~Prove the loader conversion `from_vm.rs`~~ **Done 2026-11-28** (branch loader/proved, format note 24), by removing it: one proven reader (`toit_spec::v2::image`) shared by the verifier and the core reads the image in place; the core's tables are views of the same bytes (`loader::load_accepted`), and `theorem::loaded` is derived (`loader::theorem_loaded`, `theorem_process_image`). Remaining: the verdict record's meaning (`Recorded::untrusted`: flash binding, epoch, checksum), the image derivation (one byte slice per side, `image::cast_*`, `Table::from_slice`) and the C++ initial state (`loader::started`) | the loader contract from trusted to proved, except the flash binding and the initial state | weeks | none | proof; no format change |
| 10 | Rendering trust: ~~record mutant verdicts at every gate run~~ (**done 2026-11-28**: `cxx-evidence.txt` per gate run, the gate fails unless every mutant is killed); ~~render the device configuration~~ (**compared 2026-11-28**: section `cxx-device`, 5 of 571 definitions differ, all listed, the page-size proofs run with the device values; host-only: 3 primitives and the local-time proofs); ~~render the differing device variants~~ (**done 2026-11-29**, branch proofs/primitive-leftovers: the local-time primitive's device branch was a bug and is gone, newlib's 64-bit `time_t` is a device type of `device-constants.txt`, the device OS layer of platform and architecture is rendered from each firmware configuration's Clang AST (`@device` sidecars); nothing is proved for the host configuration only); open: extend the machine-code comparison, reduce `-assume_left_to_right_evaluation` dependence | the C++ proofs mean what they say for device builds | days | none | gate, proof hygiene |
| 11 | The collector and allocator in Rust and Verus, delivering `gc_steps` and establishing `heap_model_ok` | removes `gc_equiv_trans`, `stack_copy_equiv`, `gc_owns`, the heap and stack bridges, the GC part of `resumed`, the derivation points after collections | weeks to months | the pilot (`gcbridge`) | redesign; **in progress**: the proved collector crate `verified/gc` (Verus, both widths; `verified/gc/check.sh`) is in the tree behind the opt-in TOIT_SANDBOX_RUST_GC (default off), resting on the assumptions `sandbox_gc_roots` and `sandbox_gc_verdicts` and the derivation point `entry::derive`; on hosts also its minor and sweeping collections (CMake TOIT_SANDBOX_RUST_GC_GEN, _SWEEP, default off; since 2026-12-26 the object-granular minor collection, proved memory-safe only [after gc/scavenger-fixes], and the FreeListRegion sweep, proved to be a spec collection (`gc_equiv_trans` (2))), resting on `entry::derive_scavenge`, `sandbox_gc_minor_verdicts` and `sandbox_gc_sweep_verdicts` (section 2.8: the UNPROVED parts with their plans, and the defects D1 to D5) |
| 12 | ~~IPC: prove the 7 decoder assumptions and `two_pass_room`, or a message format that a single-pass encoder and a self-bounding decoder handle~~ **Done 2026-11-28** (branch ipc/prove-assumptions): a message format with a header (the encoding's length, the number of blocks) and a table of the out-of-line blocks; the writers check their room, the decoder checks every read against the length and every block against the table, deallocate frees the table; 7 assumptions removed (`gc_owns` stays: GC-class, item 11) | removes 7 of the 11 assumptions | weeks | none | new message format, proof |
| 13 | The 4 no-verdict LP64 jobs (5 before branch loader/proved retired `image_layout_error`) and the ILP32 slow tier in a regular run | removes "for 32-bit words only" from the host statement | days (restructure fixtures) | none | proof engineering |
| 14 | Resource bounds as theorems (heap quota, mailbox, run time). **Partly done 2026-11-30** (branch proofs/resource-bounds): (a) CPU, clause 8: the spec-level theorem `theorem_cpu_step`/`theorem_cpu_quiet` (work between repeat points); ~~**14a** close the LOOP hole (section 7, item 12)~~ **done 2026-11-30** (branch fix/loop-preemption: the verifier rule `loop_calls`, a loop step's target is an INVOKE_BLOCK; new epoch 108fb4ca; no core change; +28 B of device verifier code, riscv32imac -Os; `theorem_loop_calls`, `theorem_cpu_step_checked`, `theorem_cpu_quiet_checked`); ~~**14b** the UNWIND amortization as a theorem~~ **done 2026-11-30** (branch proofs/cpu-gaps: a count of own tokens at home over the stack's values, not the verifier's kinds, since a TRY's resource throw makes token kinds without a pop; `theorem_cpu_step_bounded`, `theorem_cpu_quiet_bounded`, bound `frames * (4C + 3) + (C + 1) * stack`; the task transfer's step `theorem_transfer_step`; the cross-task sum of the transfers argued, about a week; proof only, no code or epoch change); ~~**14c** export the run-level statement~~ **done 2026-11-30, (iv) done 2026-12-01** (branch proofs/cpu-run-level: (i) `step::read_post` in every reading handler and `rread_post` in `step_r`/`step_c`/`step_cold`, (ii) `step_post` gives `ran || grew || dretry`, (iii) `cpu_run::run_inv` as `run_loop`'s loop invariant with `theorem_run_bounded` and `theorem_run_preempted` (hypothesis H-store; `nd` double-operator retries counted, 0 under H-room); ghost only, device code identical, no epoch change; (iv) the cross-task sum for the transfers ~~open~~ done 2026-12-01 (branch proofs/cpu-transfers: the measure of all tasks `cpu_tasks::gpsi`, `theorem_cpu_step_tasks`, `theorem_transfer_tasks`, `theorem_gc_tasks`, `theorem_cpu_quiet_tasks`, and `run_inv_tasks` in `run_inv` with `theorem_run_bounded_tasks`, `theorem_run_preempted_tasks`: no task-transfer exception; the bound counts the tasks in the heap at the last read, whose number only the heap quota limits; task creation needs no term; ghost only, device code identical, no epoch change); (v) the reads at the checked points as a stated conclusion, no longer by inspection of the handlers: done 2026-12-03 (branch proofs/cpu-read-coverage: `theorem_checked_ops`, the opcodes of the checked points; `cpu_run::run_reads` as a second loop invariant of `run_loop` with `theorem_run_checked_reads`, every checked point of the run so far came with a read in its own iteration that found no request; ghost only, no epoch change). (vi) the core's part of H-store: done 2026-12-03 (branch proofs/cpu-clear-discipline: a ghost `cleared` flag in `view::ReadLog`, set only by the logged `Preemption::clear(log)`, which requires a log that is not cleared whose last read found a request; the reads require a log that is not cleared; `step::clear_post` in the contracts of the 31 functions that take the log, `!log.cleared()` as a loop invariant of `run_loop`, `step::exit_clear` at its exits; `theorem_clear_discipline`; ghost only, device code identical, new epoch b66373fe for view.rs): in every run the core clears the word at most once, after the run's last read, which found a request, in the iteration that leaves the run with `RESULT_PREEMPTED`; H-store is now about the C++ alone (1.2)). History of 14c: `step_post`/`steps_post` allow a `Next` that does not advance and slow paths that are `reaches`, so a count of `run_loop` iterations needs a ghost step relation in their contracts (ghost only, no code change, about a week), and a contract for the preemption word (a new trusted item: the owner's decision) to state "returns within N steps of a request" rather than "N steps between repeat points". The second part is done without a trusted item since branch proofs/cpu-gaps: every read is an event of the ghost `view::ReadLog`, and the read sites' verified contracts say they read once and leave the run loop exactly when the read found a request (`step::read_once`; 1.2); the run-level statement can then take "every read after the request finds it" as its hypothesis about the C++. Still open (ghost only, about a week): (i) every handler's post (`step_post`/`rpost`) states that a transition that is a checked point read the word (push handlers, tail calls, BRANCH_BACK arms; a slow path may read twice: "at least one read, and the last decides"); (ii) every `Ctl::Next` is a `quiet3` step, a checked point, or a collection-only step that is not repeated (the grow-and-retry paths: a retry after a successful grow has room, so at most one per instruction; state it with a ghost "grown" flag in the run loop); (iii) the run loop's invariant carries `psi` of the state at the last read and the step count since, and its post gives "after the first read that finds a request, `run_loop` returns; between two reads at most `psi` steps, each at most one primitive call"; (iv) the cross-task sum for the transfers (clause 8). (b) Mailbox, clause 9: the inductive invariant of the C++ mailbox (ESBMC, both widths) under H1 and H2 (H3 dropped 2026-11-30: the counter guard of item 13); open: per-sender scope (policy decision), H2 by proving the encoder's error reply (the delegating-constructor work-around of process_send). (c) Heap: **the C++ accounting part done 2026-11-30** (branch proofs/heap-accounting, clause 10): the allocator's accounting as an inductive invariant over its entry points (ESBMC jobs `heap-quota-*`, both widths: base case, step per entry point, the floor at its two checking sites), with the exact slack `max(0, 1 page - M)` (since the fix of item 15; `max(0, 2 pages - M)` before); it found that a received message's blocks are not charged against the quota (section 7, item 14; **fixed 2026-12-01**, branch fix/receive-quota: the receipt is admitted against the quota, `Process::adopt_external_allocations`, and the jobs no longer assume H-RECV) and the first-limit slack (item 15; **fixed 2026-12-01**, the same branch). **The heap bound theorem done 2026-12-03** (branch proofs/heap-bound, clause 10): `quota::theorem_process_heap_bound` (Verus, both widths) over whole runs, the accounting clause in the contracts at the C++ boundary (`Machine::refines`, `prims::heap_inv`, `loader::started`, the `ffi::Allocator` contracts; new epoch 4347fb1f (c5ae707e before the merge of wip/collector-proofs)), backed by the C++ jobs: the default build's `heap-quota-*` (with the new property that a failed allocation changes no counter) and, for TOIT_SANDBOX_RUST_GC, `heap-quota-rust-*` (the copying mode's growth `copying_allocate_slow`, its external allocation, the glue's refund and the limit; the collection's contract H-GC-R a narrowed hypothesis: the collector is proved to add no page, `tn <= nf`, `verified/gc` `entry::collect_inplace`; its C++ glue's verdict surgery is model-checked, bounded (ESBMC jobs `gc-nodes-*`), and its page half (tables and page-list rebuild) was, for heaps of up to two pages, until its `gc-rebuild-*` jobs were removed on 2026-12-26; reviewed since, section 2.8 U4). The to-space: the proved in-place collector has none (its reservation of pages is 0, proved), the proved copying collector's (`statement::collect`, not linked into the VM) is at most `2 nf + 1` pages within its `PageSource::reserve` (proved), and the generational collector's is the spare page, outside the quota. Remaining: H-GC for the generational collector (the default build) as a proof instead of a hypothesis: **its accounting part done 2026-12-09** (branch proofs/h-gc-default, 1.2 heap jobs): the frame property, that a collection changes the counters only through the proved steps, is now the access check `counter-access` (Clang AST of every VM unit, host and esp32, each also with TOIT_SANDBOX_RUST_GC since branch proofs/review-mainline: the counters written only by the listed functions, called only as listed) and the ESBMC families `heap-quota-gc-old`, `-old-grow`, `-scavenge`, `-freertos` (the real driver of `two_space_heap.cc` and `ObjectHeap::gc` over the real chunk lists, from any state satisfying the invariant, bounded: two old chunks, one object, one GROW step, one registration; the inner loops by the step and phase jobs' contracts); what stays assumed is the collector's memory safety (no counter, list link or chunk descriptor written through a stray pointer; registrations refunded live and once) and the heaps beyond the bounds; a `PageSource` implementation that charges `reserve` to the quota, if the copying collector is ever linked (its contract then needs the clause); charging the generational collector's spare page (an owner decision: one page per heap on hosts, one per VM on devices); that each C++ seam is a sequence of the jobs' entry points (reviewed, as for the read-only clause); the floor as a VM-wide invariant over the sites listed in 1.2 (heap jobs) that the floor jobs do not cover (the per-heap spare page, the VM finalizer nodes of external objects, timers, groups and notifiers, chunk descriptors, `float_parse`'s transient copy: the inventory of branch proofs/uncharged-memory, which bounds each by a constant or a fraction of M; the callable finalizer nodes, unbounded before, are charged to the quota and floor-checked since that branch, step NODE, jobs `heap-quota-node`, `heap-quota-floor-node`, section 7 item 17; the copying mode's growth checks the floor through `max_external_allocation`, but no floor job runs in the TOIT_SANDBOX_RUST_GC configuration). The plan is in `opentoit-sandbox-artifacts/resource-bounds/README.md` ("Heap plan"): the wanted theorem is "a sandboxed process' heap (object pages plus external memory charged to it) never exceeds `max_heap_bytes`, and no allocation of any process takes the system below the sandbox floor"; it needs the allocator's contract to state its accounting (`ObjectHeap::reserved_heap_bytes`, `limit_`, `max_heap_size_`) as an invariant over its entry points (allocation, external allocation and free, GC page reservation `PageSource::reserve` counted against the quota, page release), the collector proof's to-space reservation bound (`2 * nf + 1` pages, proved) charged before it writes, and the floor check on every page the C++ allocates for a sandbox; ESBMC-style inductive jobs for the C++ accounting (1 to 2 weeks), the Rust collector's reservation against the quota in Verus (1 week, after item 11 lands as the default), the floor as a VM-wide invariant (1 to 2 weeks: every allocation site, external memory included) | moves quotas from "enforced and tested" to "proved" | weeks | 11 for the heap | proof; 14a a verifier or run-loop change |

## 6. Decisions for the owner

* Which items are permanent assumptions, named in the public claim:
  Verus and Z3, VeriFast, rustc and the Xtensa fork, GCC, ESP-IDF and
  FreeRTOS, the hardware. (seL4 and CompCert name theirs the same way.)
* Whether the collector stays "trusted GC-class code" (claim (ii)) or is
  rewritten in Verus first (claim (iii)).
* Whether to accept the new verification epoch of item 4 (branch
  prims/trust-round changes the spec crate and `view.rs`, both epoch
  inputs; item 3 took one on 2026-11-26, approved; every installed
  untrusted container then had to be reinstalled; since 2026-12-26/29 one
  whose certificate block was kept at install (installed by a firmware
  from d5a355134 on) is verified again at its first start and the verdict
  recorded, verified/spec/format/18-shipped-certificate.md step 5).
* Whether to make the verified core the device default (item 2; the
  format-1 untrusted path of item 1 is removed), and whether a host build
  that finds no cargo should fail instead of building without the core
  (such a build refuses every untrusted program either way).
* Whether to change the bytecode or certificate format where section 5
  says it would remove an item (8, 9; the message format of item 12 was
  changed, approved, 2026-11-28).
* Whether to sign off what remains of the read-only clause of the C++
  primitives' contract as an assumption (accepted provisionally with item
  4; since branches proofs/prims-read-only and proofs/ro-bytes proved per
  primitive for the objects and the bytes, so what remains is the seam
  and that the allocators, contract-only callees that receive the heap,
  write no program-heap byte, section 2.4); and whether to narrow
  `prim_heap_ok` to new objects that are not read-only (item 4a (b), a
  spec change and a new epoch).
* Whether trusted containers running unverified on the same core are
  acceptable in the TCB, or whether trusted programs should be verified
  at launch too (they can be: debug builds do).
* **AWAITING THE OWNER (branch proofs/heap-bound, clause 10): the
  accounting clause.** Whether to accept the accounting clause as stated:
  it extends the text of existing trusted contracts (every contract that
  ensures `Machine::refines`, `loader::started`, the `ffi::Allocator`
  contracts) without a new escape hatch, backed by the ESBMC heap jobs; it
  took a new verification epoch (4347fb1f with wip/collector-proofs
  merged). Until decided, clause 10 rests on it as a proposal.
* **AWAITING THE OWNER (branch proofs/heap-bound): charging the spare
  page.** Whether the generational collector's to-space, the spare page
  (one per heap on hosts, `large_heap_heuristics() > 60`; one per VM on
  devices), should be charged to the quota, which would change `src/` (a
  scavenge would need a page of room under the limit), or stay outside the
  bound as stated now.
* **Decided 2026-12-19: the proved collector's new texts.** A trusted
  text goes into force after an independent critical review instead of
  the owner's approval; the proved collector should become the default
  where possible; parts not fully proved are acceptable when each has a
  written proof plan and is listed as UNPROVED. T1 (`entry::derive_minor`),
  T2 (`sandbox_gc_minor_verdicts`), the aging sentences,
  the combined modes, `sandbox_gc_sweep_verdicts` with its evacuation
  extension and H-GC-R's evacuation variant were in force from that day until 2026-12-26
  by independent review, for the hosts' builds with the CMake options
  TOIT_SANDBOX_RUST_GC_GEN, _SWEEP or _EVACUATE (section 2.8, with the
  UNPROVED parts and their plans). H-GC-R's evacuation variant amends the
  heap-quota argument of clause 10, whose accounting clause is still
  AWAITING THE OWNER (above): clause 10's bound for the evacuating build
  has that clause's status.
  The commit of 2026-12-26 removed the code that T1, the aging and split
  sentences, the combined modes with an evacuation, the evacuation
  extension and H-GC-R's evacuation variant describe: they are no longer
  in force. `sandbox_gc_minor_verdicts` and `sandbox_gc_sweep_verdicts`
  were rewritten for the new code, with what of it is UNPROVED (section
  2.8); under this decision the rewritten texts go into force after their
  own independent review. The extension of `Heap::set_word`'s contract
  (verified/core/TRUSTED.md), put into force the same day, stays in force:
  its code did not change.

## 7. Discrepancies found while writing this

Between prose and theorems:

1. `verified/core/src/theorem.rs` (module comment): "`run_post` says the
   loop never reports a stuck state of the spec and never takes a fatal
   path". `run_post` constrains only preempted and yielded results. The
   step-level contract (`step_post`) does restrict stuck results to the
   resource limit, but that is not exported, and `run_loop` has a fatal
   path (a program-heap range that wraps). Fixed 2026-11-26 (branch
   prims/trust-round, roadmap item 5): `run_post` now says it, with the
   wrap check as the one other stuck report, and the comment says so.
2. The same comment says the composition holds "for any number of runs
   and steps" without a theorem; now `theorem_process`.
3. `verified/spec/SOUNDNESS.md` showed the theorem without the
   hypothesis `!p.unchecked`, described `reachable` without saying that
   it excludes collections, and gave two conflicting stale counts.
   Fixed.
4. `docs/sandbox-policy.md`, "Known gaps": "the interpreter is proven
   to follow it" without the leaf contracts; "Nothing has run on real
   hardware yet" and "host-only" are stale. Fixed.
5. `verified/core/src/ffi.rs` (`Accepted::trusted_program`): "A wrong
   program can crash the VM, it cannot reach an untrusted process". A
   miscompiled trusted program that corrupts memory can affect untrusted
   processes; the token only keeps untrusted processes off the trusted
   path. Not changed (an epoch input); recorded here and in 2.3.
6. `verified/core/TRUSTED.md` and `DESIGN.md` name
   `toit_v2_lookup_primitive` and `toit_v2_call_primitive`, which are now
   one entry, `toit_v2_primitive`. Fixed in TRUSTED.md section 8; the
   DESIGN.md table and `spec/src/v2/prim.rs` (an epoch input) still use
   the old names.
7. `verified/core/OBLIGATIONS.md`: "106 of the 143 allowed" leaves out
   the 7 timer and events primitives (150), and "remaining 37" is 44.
   Fixed (DESIGN.md's "143 allowed, 37 in C++" is not changed).
8. `verified/core/OBLIGATIONS.md` section 1 and `verified/core/DESIGN.md`
   section 9 repeated the overstatement of item 1, and DESIGN.md said
   that Verus checking every precondition gives the result "for any
   number of runs": `run_loop` is called from plain Rust, so its
   precondition on every run is the theorems plus the trusted glue.
   Fixed.
9. `verified/core/TRUSTED.md` section 0 says no accessor of VM memory is
   trusted and section 1 that the derivation points are the only places
   permissions arise; `Runtime::allocation_window` and
   `inline_page_metadata` are permission sources too (listed under "Not
   memory"), and the aligned load, the checked loop's raw accessors and
   the preemption word are trusted accessors. Not changed.
10. `verified/verification-epoch.cmake` says its inputs define "what the
   verified core assumes of an accepted program"; `prog_rel`, `refines`
   and the views are not inputs (section 2.3). Not changed (roadmap 6a).
11. `verified/TRUSTED.toml`'s header says it lists the core and spec
   crates; it also lists 44 vmverify items. `verified/vmverify/README.md`
   ("What is trusted") omits `device.rs` and `lib.rs`. Not changed.
12. (Branch proofs/resource-bounds, 2026-11-30.)
   `verified/spec/format/19-builtins-proposal.md` says of LOOP_REPEAT and
   LOOP_ARRAY "Preemption: every iteration calls the block, and the call
   checks the watermark". True of the compiled code, not of accepted
   code: the verifier constrains a loop step's kinds, not that its target
   calls, and the core's loop steps do not read the watermark. An
   untrusted program with the loop body `POP 2; LOAD_SMI_0; STORE_LOCAL 1`
   before LOOP_REPEAT is accepted, never returns to the scheduler, and the
   run-time limit's kill never takes effect (host repro in
   `opentoit-sandbox-artifacts/resource-bounds/loop-repro/`). Not fixed
   on that branch. Fixed on branch fix/loop-preemption (2026-11-30): the
   verifier requires the target to be an INVOKE_BLOCK (`verifier::loop_calls`),
   note 19 says so, `theorem_loop_calls` proves the consequence, and the
   round-6 battery checks the rejection.

   **Which loops the compiler emits, and why each passes the rule**
   (branch fix/loop-forms, 2026-12-09; the question was whether
   `10.repeat: sum += it` still works, or whether the compiler must add a
   check). It works, unchanged: no compiler, verifier or core change was
   needed. The compiler emits a loop step in exactly two methods of an
   image, the library's `SmallInteger_.repeat` and `SmallArray_.do_`
   (`byte_gen.cc`, `generate_intrinsic_v2`, the bodies of the intrinsics
   `smi-repeat` and `array-do`), each in the shape `LOAD_NULL; BRANCH_S
   test; body: INVOKE_BLOCK 2; test: LOOP_REPEAT|LOOP_ARRAY back=2, slot
   1`: the step's target is the call of the method's *block parameter*.
   A program's own loops never contain a loop step: a `repeat` or `do`
   in user code is an ordinary call (`INVOKE_VIRTUAL` or `INVOKE_STATIC`)
   that passes a block (`LOAD_METHOD` of the block's method,
   `LOAD_BLOCK`), and a block is always compiled to its own method (kind
   3), entered only by INVOKE_BLOCK; the compiler has no inliner of
   methods or blocks at any optimization level (its optimizations inline
   constant globals only), so a block body is never moved into the loop.
   Every iteration of a `repeat`/`do` therefore pushes the block's frame,
   where the core reads the preemption flag (`rcalls::call_fast` behind
   `rblocks::op_invoke_block`, the machine path through `push_call`).
   The library's other loops are `while`/`for` loops (a checked
   BRANCH_BACK_S) that call a block, or built on `repeat`/`do_`. Listings
   at -O1 and -O2, identical shapes (`asm dump`, `asm loops`;
   `opentoit-sandbox-artifacts/loop-forms/`):

   | Source form | Bytecode of the loop | Checked point per iteration | Accepted |
   |---|---|---|---|
   | `10.repeat: sum += it` | caller: `LOAD_METHOD blk; LOAD_SMI_U8 10; LOAD_BLOCK; INVOKE_VIRTUAL repeat`; `SmallInteger_.repeat`: `INVOKE_BLOCK 2` / `LOOP_REPEAT` back 2 | INVOKE_BLOCK (block frame push) | yes |
   | `n.repeat: foo it` | as above; the block method calls `foo` (INVOKE_STATIC) | INVOKE_BLOCK, and the INVOKE_STATIC | yes |
   | `10.repeat: \| i \| ...` | as above (the parameter is the block's argument) | INVOKE_BLOCK | yes |
   | `b := : ...; 10.repeat b` | identical to the literal block (a block variable is the stack block, not a value) | INVOKE_BLOCK | yes |
   | nested `repeat`s | each level a call of `repeat`; the outer block method contains the inner call | INVOKE_BLOCK of each level | yes |
   | `10.repeat: null` (empty body) | the block method is `LOAD_NULL; RETURN` | INVOKE_BLOCK | yes |
   | `continue.repeat` | a `RETURN`/`RETURN_NULL` of the block method | INVOKE_BLOCK | yes |
   | non-local `return`, `throw` in the block | NON_LOCAL_RETURN / a raise; both leave the loop's frame | INVOKE_BLOCK (each started iteration) | yes |
   | `array.do` (`Array_`) | caller: call of `Array_.do` (`do_ size block`); `SmallArray_.do_`: `INVOKE_BLOCK 2` / `LOOP_ARRAY` back 2 | INVOKE_BLOCK | yes |
   | `list.do`, `(List n).do` | `List_.do` -> `array_.do_`: `SmallArray_.do_` (LOOP_ARRAY) or, above 500 elements, `LargeArray_.do_` (`repeat` over the arraylets, each `do_`) | INVOKE_BLOCK | yes |
   | `list.do --reversed` | `List.do --reversed`: `size.repeat: block.call ...` | INVOKE_BLOCK (both blocks) | yes |
   | `ByteArray.do`, `Deque.do` | library `size.repeat: block.call this[it]` (a deque through its backing list's slice) | INVOKE_BLOCK (both blocks) | yes |
   | `string.do` | library `for` loop calling the block | BRANCH_BACK_S, and INVOKE_BLOCK | yes |
   | `map.do`, `set.do` | `hash-do_` (format 2: the intrinsic falls back to its Toit body), then a library `while` loop calling the block | BRANCH_BACK_S, and INVOKE_BLOCK | yes |
   | `for` / `while` (with `break`, `continue`) | `INVOKE_LT; BRANCH_IF_FALSE_S; ...; BRANCH_BACK_S` | BRANCH_BACK_S | yes |
   | a lambda where a block is expected (`10.repeat l`) | not legal: a compile error ("Method does not take any non-block arguments") | n/a | n/a |

   Measured: `asm loops` finds two loop steps per image, both `-> INVOKE_BLOCK`;
   the program of every form runs untrusted at -O0, -O1 and -O2. (Before
   branch compiler/untrusted-task-stores, -O0 images were rejected by the
   verifier for an unrelated reason: at -O0 the
   compiler emitted field setters `LOAD_LOCAL_0; STORE_FIELD_THIS; RETURN`,
   rejected with "STORE_FIELD_THIS rejected with kinds [Val, Val, Val]";
   even `main: print "hi"` was rejected. The setter was the task's `id_=`:
   at -O0 field assignments stayed setter calls, so the call of `id_=` in
   `RpcSynchronizer_.send` (lib/rpc/rpc.toit, its own field) kept the
   task's setter, which stored a field the VM owns (`this_store_ok`).
   Since branch compiler/untrusted-task-stores the compiler emits the
   checked STORE_FIELD for that setter in checked code, which raises
   INVALID_PROGRAM on a task at run time (`field_writable`), so the
   checked -O0 output of the sandbox test programs verifies. The SDK
   (`toit compile --untrusted`, `toit run --untrusted`) refused -O0 from
   branch compiler/sandboxed-switch (by decision of 2026-12-19) until
   branch compiler/untrusted-o0 (also 2026-12-19), which allows it again:
   every program of the sandbox tests and of `tests/*.toit` that verifies
   at -O1 (628) verifies at -O0 too and runs untrusted with the same exit
   code and output (but 5 whose outputs differ by design: random numbers,
   timestamps, process ids, a class id). The optimization level was never part of the guarantee: the
   verifier does not see it, and a -O0 program that verifies is covered by
   the theorem like any other. Sandboxed programs are compiled at -O1 by
   default.) Regression tests: `tests/sandbox/loop-forms-test.toit`
   (every form, untrusted, results checked), `loop-forms-opt-test.toit`
   (compiled at -O0, -O1 and -O2, run untrusted), and
   `quota-run-time-loop-forms-test.toit` (a sandbox spinning in each of 16
   forms, 125 million block calls, 0.8 to 8.7 s unpreempted on the host,
   is killed with EXIT-CPU-BUDGET at a 20 ms run-time limit). The rule
   is tied to the compiler only through this shape; a compiler that
   inlined a block into `repeat` would be rejected, not run unchecked.
13. (Branch proofs/resource-bounds.) `Process::queue_reply_notice_locked`
   adds an error reply without checking that `mailbox_count_ + 1` and
   `mailbox_bytes_ + size` are representable; with a count quota of 0
   (unlimited) at `INTPTR_MAX` queued messages it overflows. Unreachable
   in practice (memory); found by the ESBMC job `mailbox-quota-notice`,
   which assumed the mailbox far from `INTPTR_MAX`. Fixed on branch
   mem/two-worker-stability: the function ends the sandbox
   (`lose_reply_locked`) when the counters would not be representable; the
   job no longer has that hypothesis.
14. (Branch proofs/heap-accounting.) **A received message is not charged
   against the heap quota.** `MessageDecoder::register_external_allocations`
   adds a message's out-of-line blocks to the receiver's external memory
   without an admission check, from `task_receive_message`,
   `main_arguments` and `spawn_arguments`; the only gate is
   `task_has_messages` (refused above the limit), a separate primitive a
   sandbox need not call (and the library's loop, which calls it, still
   overshoots by one message). On the host a sandbox with a 2,000,000-byte
   quota that sends itself messages of 8 x 30 KB byte arrays and receives
   them with `task-receive-message_` holds 30,960,000 bytes of received
   byte arrays (15.5 x its quota) before its small objects fill the heap
   (`opentoit-sandbox-artifacts/heap-accounting/repro/`). The floor still
   holds (the blocks were checked when sent). Found by the ESBMC job
   `heap-quota-receive` (the RECEIVE step without H-RECV). **Fixed
   2026-12-01** (branch fix/receive-quota): `register_external_allocations`
   charges the blocks through `Process::adopt_external_allocations`, which,
   for a heap with a quota, admits their sum as one external allocation
   (`should_allow_external_allocation`) and charges nothing otherwise; a heap
   without a quota (trusted code) takes them unchecked, as before. Refused
   for now (`EXTERNALS_NO_ROOM`), the three primitives give the blocks back
   (`remove_disposing_finalizers`) and fail with `ALLOCATION_FAILED`: the
   message (or the arguments) stays whole and queued, the interpreter
   collects and retries, and a receiver whose own live data leaves no room
   gets the error. Refused for good (`EXTERNALS_NEVER_FIT`: the blocks
   exceed the quota less the page a heap always holds, so no collection
   can make room), `task_receive_message` drops the message like a
   malformed one (the receive gives null) instead of letting it block the
   mailbox, and `main_arguments`/`spawn_arguments` free the arguments and
   fail with `QUOTA_EXCEEDED` (the process can't start). docs/sandbox-policy.md,
   "Quotas", states the rule. The retry rule is proved for the new paths
   (VeriFast, `oom_clean`, both widths; mutants `receive-admission-*`,
   `receive-never-fit-oom`), H-RECV is gone, `heap-quota-receive` became
   the mutant `heap-quota-receive-unchecked`. Tests:
   tests/sandbox/quota-heap-receive-test.toit (the reproducer),
   quota-heap-receive-never-fits-test.toit, quota-heap-arguments-test.toit,
   quota-heap-receive-trusted-test.toit, and since branch
   fix/receive-quota-ilp32 quota-heap-receive-inline-test.toit (the
   message's inline part, decoded by ordinary allocation). With 4 kB pages
   (devices, the 32-bit host build with `TOIT_HOST_SMALL_PAGES`) a 30 KB
   byte array is external, and sending it transfers its buffer and empties
   the sender's array: the reproducer's later messages carried nothing, so
   on that build it passed its quota check vacuously ("ATTACK SUCCEEDED":
   240 KB held, under the 2 MB quota) and the never-fits test's last step
   received empty arrays. Not a hole (the admission is the same for
   transferred and copied blocks); the reproducer now sends 3,000-byte
   arrays, which every page size keeps in the heap and copies, and fails
   on both builds without the admission (2.35 MB and 2.38 MB held).
15. (Branch proofs/heap-accounting.) The first limit of a heap is computed
   before its quota is installed: the `ObjectHeap` constructor sets `L = 2
   pages` with `max_heap_size_` still 0, and the `Process` constructor
   only updates the pending limit; until the first primitive returns, a
   heap whose quota is below two pages (64 KB LP64, 8 KB ILP32) can reach
   two pages (`heap-quota-slack`). No default is that small. **Fixed
   2026-12-01** (branch fix/receive-quota): `Process::Process` sets
   `limit_ = pending_limit_` after `update_pending_limit()`; the slack is
   the initial page alone, `max(0, 1 page - M)`, and the invariant's limit
   bound `L <= M` (the base case `heap-quota-run` checks `L = P`; mutant
   `heap-quota-run-first-limit`; not observable from Toit on the host: the
   window closed at the first primitive, `main-arguments_`, or allocation
   retry of the core, which both call `leave_primitive`). Not fixed (other
   items of this entry): the remaining two. Also,
   `Process::sandbox_heap_room` and `sandbox_start_check` add the floor
   and the growth headroom unchecked: host flags summing above
   `INT32_MAX` overflow on a 32-bit host (configuration only; H-CFG).
   **`sandbox_start_check` fixed 2026-12-03** (branch
   proofs/audit-leftovers: the job `sandbox-start/ILP32` found the
   overflow; with floor and headroom of 1.5 GB each the wrapped mark let a
   sandbox start with nothing free): the mark is computed in 64 bits
   (mutant `sandbox-start-mark-overflow`). `sandbox_heap_room` keeps H-CFG
   in the heap jobs. And
  on hosts the simulated system heap counts a sandbox's heap only up to
  `INTPTR_MAX / 4` (`Process::count_simulated_heap` clamps there): above
  it (512 MB on a 32-bit host) the heap's growth is not counted and the
  floor check sees stale free bytes; `heap-quota-floor-external` ILP32
  found an external string and the old-space page of its header both
  admitted against the same room (host simulation only; the jobs assume
  quotas below the clamp, H-SIM).
16. (Branch proofs/heap-bound, 2026-12-03.) The copying mode's growth
   (`TwoSpaceHeap::copying_allocate_slow`, TOIT_SANDBOX_RUST_GC) refused
   an object larger than a page with `size + SENTINEL_SIZE >= page`, a sum
   that wraps: a size within `SENTINEL_SIZE` of the word's top passed, took
   a page (within the limit and the floor: the bound held) and then failed
   in it, so the failed allocation left the heap a page larger
   (`heap-quota-rust-grow`, property "a failed allocation leaves the
   counters as they were", LP64: size `2^64 - 8`). No caller passes such a
   size (the allocators' sizes are bounded by their lengths' checks), but
   the core's `ffi::Allocator` contract says a failed allocation leaves the
   heap view, counters included. **Fixed** in the same branch: `size >=
   page - SENTINEL_SIZE` (mutant `heap-quota-rust-size-wrap` puts the sum
   back). Also noted, not changed: on 32-bit hosts `rust_gc_trusted_room`
   multiplies its KB knob by 1024 in a word (a knob above 2^21 KB wraps;
   trusted heaps only; hypothesis H-ROOM bounds the room).
17. (Branch proofs/uncharged-memory, 2026-12-09.) **The callable finalizer
   nodes were outside the heap quota and the floor, without bound.**
   `add_finalizer` mallocs a node (`ToitFinalizerNode` or
   `WeakMapFinalizerNode`: 20 bytes, 32 of system heap on a classic
   ESP32) per call; a collection queues the node of a dead object for the
   program's finalizer task and clears the object from it, so the node
   holds no heap memory and stays until the program runs its finalizers,
   which a program that never yields does not. A sandboxed program that
   registered a finalizer on a fresh object and dropped it, in a loop,
   held one node per call: 300,000 nodes, 8.8 MB of peak resident set on
   the 32-bit host build with 4 KB pages against a heap quota of 32 KB
   (64-bit hosts, 64 KB quota: 14.3 MB); on a device the 130 KB of free
   system heap after about 4,000 calls, with no floor check
   (tests/sandbox/finalizer-node-quota-test.toit). With live keys the
   nodes were bounded by the quota, at about 4 times it (a key of one
   word and its list slot per 32-byte node). **Fixed** in the same branch:
   a callable node is charged to the heap's external memory
   (`CALLABLE_FINALIZER_NODE_BYTES`, the node rounded to two words plus a
   two-word header) by its constructor and refunded by its destructor,
   and `ObjectHeap::prepend_callable_finalizer` admits it first against
   the quota and the floor (`admit_callable_finalizer_node`, as
   `AllocationManager` admits a buffer); a refused registration fails with
   `MALLOC_FAILED` and changes no counter of the invariant and nothing the
   program sees (the retry rule): the admission writes only the heap's
   `last_allocation_result_` and, on hosts with a simulated system heap,
   the simulated counters (`count_simulated_heap`), as `AllocationManager`
   does; the interpreter collects (`MALLOC_FAILED`: idle processes first,
   then, trying hard, every process, as for any primitive failing so: a
   sandbox at its quota can cause VM-wide collections, not new) and
   retries, then the program gets the error. The test's
   program now stops after 896 nodes. The heap jobs' step NODE
   (`heap-quota-node`, `heap-quota-floor-node`; mutants
   `heap-quota-node-unadmitted`, `-node-refund-lost`,
   `heap-quota-floor-node-skipped`) proves the accounting and the floor of
   both operations; the collection jobs' finalizer passes may refund
   nodes (S6). The VM finalizer nodes of external objects are not
   charged (1.2, the inventory: at most 17% of M).

Between documents (not changed here; see the reports of this review):
`verified/cxx/annotated/README.md` has stale counts (constants checks,
proof runs; the decoder's assumptions: gone since branch
ipc/prove-assumptions), says "unbounded" in its
introduction while many parts are bounded, and discusses 3 of the 5
no-verdict jobs; docs/format2-migration.md describes 16-byte method
records (`TMT1`) where the code has 4-byte records (`TMT2`); round 4 of
the red team lists F-TIMEINFO as open while the primitive audit lists it
as fixed and proved; the round-2 battery is stale and not in the gate.
