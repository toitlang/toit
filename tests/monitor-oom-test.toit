// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

// Uses monitors in tasks that can't grow their stack, because the heap is full.
//
// The code that unlocks a monitor and wakes the waiting tasks makes calls. If those
// had to grow the stack while the heap was full, they failed: the monitor stayed
// locked, or the waiting tasks were never woken.
//
// A task starts with a small stack. Each probe runs in a new task, fills the
// heap, uses up a part of the stack, and then uses a monitor. The probes differ in
// how much of the stack is left, so that every call in the implementation of
// monitors gets to be the one that fails.
//
// What is a call, and how much stack the calls need, depends on the optimization
// level, so monitor-oom-test-compiler.toit runs this with the other levels.

import expect show *
import system

// Small, because the test fills the heap thousands of times.
HEAP ::= 80_000

monitor M:
  value := 0
  // Set if one of the methods below sees the monitor in a wrong state.
  is-broken := false

  set x/int -> none:
    value = x

  wait-for x/int -> none:
    try:
      await: value == x
    finally:
      // Nobody is waiting anymore, also if the call failed.
      if await-head_: is-broken = true

  time-out -> none:
    try:
      try-await --deadline=0: false
    finally:
      // We must have the lock again, also if the call failed.
      if not identical Task_.current owner_: is-broken = true

  // Holds the lock until another task waits for it, or until $is-done returns true.
  hold [is-done] -> none:
    while not waiters-head_ and not is-done.call:
      ballast = null
      yield

  is-idle_ -> bool:
    return not owner_
        and not waiters-head_ and not waiters-tail_
        and not await-head_ and not await-tail_

is-oom exception -> bool:
  return exception == "OUT_OF_MEMORY"

// The objects that fill the heap.
ballast/any := null

/** Allocates until not even a small object fits. */
fill -> none:
  SIZES.do: | size/int |
    catch:
      while true:
        array := Array_ size
        array[0] = ballast
        ballast = array

SIZES ::= #[100, 1]

// How deep in the stack the heap is filled. If this is too small, all the probes
// run out of memory, and if it is too large, none do. The stack grows and shrinks
// at other depths when words are smaller.
FILL-DEPTH ::= system.BYTES-PER-WORD == 4 ? 95 : 25

// Two functions with frames of different sizes, since they have a different
// number of parameters. Together, they can use up almost any number of stack slots.
dive-a a/int b/int action/Lambda -> none:
  if a == 0:
    dive-b b 0 0 action
    return
  dive-a (a - 1) b action

dive-b b/int unused1/int unused2/int action/Lambda -> none:
  if b == 0:
    action.call
    return
  dive-b (b - 1) unused1 unused2 action

/**
Calls $action in a new task with a full heap, and with less stack for larger
  $a and $b.
Waits for $delay-us after filling the heap, without processing messages.
Returns whether the action ran to the end.
*/
probe a/int b/int --delay-us/int=0 action/Lambda -> bool:
  done := false
  succeeded := false
  task::
    exception := catch:
      // Makes sure that the task has a timer, since creating one needs memory.
      sleep --ms=0
      // The garbage collector shrinks the stack while the heap is being filled,
      // but leaves room below the current frame. Filling the heap from
      // deep in the stack gives the probe enough room to succeed for small $a.
      dive-a FILL-DEPTH 0:: fill
      end := Time.monotonic-us + delay-us
      while Time.monotonic-us < end: null
      dive-a a b action
      succeeded = true
    ballast = null
    if exception and not is-oom exception: throw exception
    done = true
  while not done:
    yield
    // The other tasks must not run out of memory while the probe is waiting.
    ballast = null
  return succeeded

main:
  set-max-heap-size_ HEAP
  // Runs everything once, so that globals are initialized.
  (M).set 1
  sleep --ms=1
  finalized := false
  add-finalizer (List 1):: finalized = true
  while not finalized:
    fill
    ballast = null
    yield

  test "unlock": | a b | test-unlock a b
  test "wake": | a b | test-wake a b
  test "wait": | a b | test-wait a b
  test "contend": | a b | test-contend a b
  test "time-out": | a b | test-time-out a b
  test "notify": | a b | test-notify a b
  test "finalize": | a b | test-finalize a b
  test "critical": | a b | test-critical a b
  print "done"

test name/string [block] -> none:
  successes := 0
  failures := 0
  50.repeat: | a/int |
    6.repeat: | b/int |
      if block.call a b: successes++
      else: failures++
  print "$name: $successes succeeded, $failures ran out of memory"
  // Otherwise the probes don't test anything.
  expect successes > 0
  expect failures > 0

/** The monitor must be unlocked when the call returns or throws. */
test-unlock a/int b/int -> bool:
  m := M
  succeeded := probe a b:: m.set 1
  expect m.is-idle_
  return succeeded

/** A waiting task must be woken if the state changed, also if the call throws. */
test-wake a/int b/int -> bool:
  m := M
  woken := false
  task::
    m.wait-for 1
    woken = true
  while not m.await-head_: yield
  succeeded := probe a b:: m.set 1
  if m.value != 1:
    // The task didn't get to take the lock.
    expect-not succeeded
    m.set 1
  with-timeout --ms=2_000: while not woken: sleep --ms=1
  expect m.is-idle_
  return succeeded

/** A task that fails to wait must not stay in the queue. */
test-wait a/int b/int -> bool:
  m := M
  finished := false
  task::
    while not finished:
      ballast = null
      if m.await-head_: m.set 1
      yield
  succeeded := probe a b:: m.wait-for 1
  finished = true
  expect-not m.is-broken
  expect m.is-idle_
  return succeeded

/** The same for a task that fails to wait for the lock. */
test-contend a/int b/int -> bool:
  m := M
  finished := false
  is-broken := false
  task:: m.hold: finished
  while not m.owner_: yield
  succeeded := probe a b::
    try:
      m.set 1
    finally:
      if m.waiters-head_: is-broken = true
  finished = true
  while m.owner_: yield
  expect-not is-broken
  expect m.is-idle_
  return succeeded

/** A task that fails to wait must still own the monitor in the rest of the method. */
test-time-out a/int b/int -> bool:
  m := M
  succeeded := probe a b:: m.time-out
  expect-not m.is-broken
  expect m.is-idle_
  return succeeded

/** A notification must not get lost if the task that handles it runs out of memory. */
test-notify a/int b/int -> bool:
  woken := false
  task::
    sleep --ms=1
    woken = true
  yield
  // The timer expires during the delay, so the yield handles its notification.
  succeeded := probe a b --delay-us=2_000:: yield
  // Doesn't sleep, since that uses the same monitor and could wake the task.
  deadline := Time.monotonic-us + 2_000_000
  while not woken:
    expect Time.monotonic-us < deadline
    yield
  return succeeded

/** The program must survive if the finalizer task runs out of memory. */
test-finalize a/int b/int -> bool:
  // Filling the heap finds out that the object is garbage.
  add-finalizer (List 1):: null
  return probe a b::
    // Also keeps the heap full while the finalizer task runs.
    full := ballast
    3.repeat: yield
    full = null

/** A task must leave its critical regions. */
test-critical a/int b/int -> bool:
  count := -1
  succeeded := probe a b::
    self := Task_.current
    try:
      critical-do --no-respect-deadline: null
    finally:
      count = self.critical-count_
  expect count <= 0
  return succeeded
