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

// Internal functions for finalizer handling.

pending-finalizers_ ::= FinalizationStack_

monitor FinalizationStack_:
  static IDLE-TIME-MS ::= 50
  static FINALIZER-ATTEMPTS ::= 20
  lambdas_ ::= []
  task_ := null

  add lambda/Lambda -> none:
    lambdas_.add lambda
    try:
      ensure-finalization-task_
    finally: | is-exception _ |
      // There isn't enough memory for the task. The caller keeps the lambda
      // and adds it again later.
      if is-exception: lambdas_.remove-last

  wait-for-next -> Lambda?:
    deadline := Time.monotonic-us + IDLE-TIME-MS * 1_000
    try-await --deadline=deadline: not lambdas_.is-empty
    // If we got a lambda, we must return it and deal with even if we timed out.
    return lambdas_.is-empty ? null : lambdas_.remove-last

  ensure-finalization-task_ -> none:
    if task_ or lambdas_.is-empty: return
    // The task code runs outside the monitor, so the monitor
    // is unlocked when the finalizers are being processed but
    // locked when the finalizers are being added and removed.
    task_ = task --name="Finalization task" --background::
      self ::= Task.current
      try:
        while not self.is-canceled:
          next/Lambda? := null
          if lambdas_.is-empty:
            // Waiting handles messages and needs a timer. If there isn't enough
            // memory for that, end the task: nobody could catch the exception.
            catch: next = wait-for-next
            if not next:
              if lambdas_.is-empty: break
              continue
          else:
            next = lambdas_.remove-last
          // A finalizer that ran out of memory hasn't released its resource, and nobody
          // else does. Only print the first trace.
          attempts := 0
          while is-out-of-memory_ (catch --trace=(attempts == 0): next.call):
            if ++attempts >= FINALIZER-ATTEMPTS: break
            wait-for-memory_
      finally:
        task_ = null
        // An exception would end the process.
        while (catch: ensure-finalization-task_): wait-for-memory_
