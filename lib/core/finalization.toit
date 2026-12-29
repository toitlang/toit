// Copyright (C) 2022 Toitware ApS. All rights reserved.
// Use of this source code is governed by an MIT-style license that can be
// found in the lib/LICENSE file.

/**
Support for finalization.
*/

/**
Registers the given $lambda as a finalizer for the $object.

Calls the finalizer if all references to the object are lost. (See limitations below).

# Errors
It is an error to assign a finalizer to a smi or an instance that already has
  a finalizer (see $remove-finalizer).
It is also an error to assign null as a finalizer.
# Warning
Misuse of this API can lead to undefined behavior that is hard to debug.

# Advanced
Finalizers are not automatically called when a program exits. This is also true for
  objects that weren't reachable anymore before the program exited.
An arbitrary amount of time may pass from the $object becomes unreachable and
  the finalizer is called.
*/
add-finalizer object lambda -> none:
  if object is Map: throw "WRONG_OBJECT_TYPE"
  add-gc-processing_ object lambda

add-gc-processing_ object lambda -> none:
  #primitive.core.add-finalizer

/**
Unregisters the finalizer registered for $object.
Returns whether the object had a finalizer.
*/
remove-finalizer object -> bool:
  #primitive.core.remove-finalizer

/**
Adds the $finalizer to the $object, and then calls $create.
Returns the result of $create, which is typically a native resource that the
  $finalizer releases.

Adding a finalizer allocates. If it is added first, then a lack of memory can't leave
  a resource behind that nobody releases.

If $create throws, removes the finalizer again. Otherwise the $object and the finalizer
  would only be released once the finalizer has run. That never happens while
  a program tries again without yielding, and it would run out of memory.
*/
create-with-finalizer_ object/any finalizer/Lambda [create] -> any:
  add-finalizer object finalizer
  try:
    return create.call
  finally: | is-exception _ |
    if is-exception: remove-finalizer object

// Internal functions for finalizer handling.

pending-finalizers_ ::= FinalizationStack_

/**
The task that runs the finalizers, if there is one.

Finalizers often run when there is little memory, so this task must be able to run
  out of memory at any point without ending the program, even before its
  first line. In that case the task ends (see $Task_.evaluate_), and the remaining
  finalizers stay in $pending-finalizers_. The next finalizer that is added starts
  a new task for all of them.
*/
finalization-task_/Task_? := null

monitor FinalizationStack_:
  static IDLE-TIME-MS ::= 50
  lambdas_ ::= []

  add lambda/Lambda -> none:
    lambdas_.add lambda
    ensure-finalization-task_

  wait-for-next -> none:
    deadline := Time.monotonic-us + IDLE-TIME-MS * 1_000
    try-await --deadline=deadline: not lambdas_.is-empty

  ensure-finalization-task_ -> none:
    if lambdas_.is-empty: return
    if finalization-task_ and finalization-task_.state_ != Task_.STATE-TERMINATED: return
    // The task code runs outside the monitor, so the monitor
    // is unlocked when the finalizers are being processed but
    // locked when the finalizers are being added and removed.
    finalization-task_ = (task --name="Finalization task" --background:: run-finalizers_) as Task_

  run-finalizers_ -> none:
    self ::= Task.current
    while not self.is-canceled:
      if lambdas_.is-empty:
        // Waiting only avoids creating a new task for the next finalizer, so it
        // doesn't matter if there isn't enough memory for it.
        catch: wait-for-next
        // If we got a lambda, we must deal with it even if we timed out.
        if lambdas_.is-empty: break
      next/Lambda? := null
      catch --trace:
        // Removes the lambda as late as possible, so it isn't lost if there isn't
        // enough memory to get here.
        next = lambdas_.remove-last
        next.call
      if not next: throw "OUT_OF_MEMORY"
    // We didn't run out of memory, so finalizers that are added from now
    // on need a new task right away.
    finalization-task_ = null
    ensure-finalization-task_
