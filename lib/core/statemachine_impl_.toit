// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by an MIT-style license that can be
// found in the lib/LICENSE file.

import .exceptions
import .monitor-impl_
import .objects
import .task
import .time
import .timer
import .utils

/**
The super class of all statemachines.

A statemachine handles one event at a time. An event is a call from the outside,
  including the code of `run`, which has its own task. If the event changes the
  state, then the change is part of the event.

The compiler translates the states to subclasses of $__State__, and inserts the
  calls to the methods here. See `src/compiler/statemachine.cc`.

This isn't a monitor, because the methods of a statemachine may call each other, and
  because the queues of a monitor would need memory in every machine.
*/
class __StateMachine__:
  // The task that handles an event.
  __owner_/Task_? := null

  // The queues of the tasks that wait. Only allocated if a task has to wait.
  __queues_/__Monitor__? := null

  // The innermost active state. Null until the constructor is done.
  __state_ := null

  // Set from the `become` until the machine is in the new state.
  __change_/__StateChange__? := null

  /** Runs the $block as one event. */
  __event_ [block]:
    self := Task_.current
    // A method that calls another method is still in the same event.
    if identical __owner_ self: return block.call
    __acquire_ self
    result := null
    try:
      result = block.call
    finally: | is-exception _ |
      change := __change_
      if not change:
        // The common case: the event didn't change the state.
        __release_ self
      else if not identical change.lent-to_ self:
        // The state doesn't change if there was an exception.
        if is-exception: __change_ = null
        __finish_ self
    return result

  /** Runs the $block as event, if the $state is still active. */
  __event-in_ state/__State__ [block]:
    return __event_:
      if not __is-active_ state: throw "STATE_CHANGED"
      block.call

  /** Changes the state, if necessary, and allows other tasks to use the machine. */
  __finish_ self/Task_ -> none:
    change := __change_
    if not change:
      __release_ self
      return
    __change-state_ change self
    __change_ = null
    __release_ self
    // The code of a `run` called a method that led to a different state.
    if change.cancels-self_: self.cancel
    failure := change.failure_
    if failure: rethrow failure.value failure.trace

  /**
  Whether another task is changing the state, and waits for the task $self to
    finish the `run` code of the old state.
  */
  __is-lent-to_ self/Task_ -> bool:
    change := __change_
    return change != null and identical change.lent-to_ self

  __acquire_ self/Task_ -> none:
    if not __owner_:
      __owner_ = self
      return
    is-non-critical ::= self.critical-count_ == 0
    deadline := self.deadline
    timer/Timer_? := deadline ? self.acquire-timer_ __waiting-tasks_ : null
    try:
      // The ownership might be lent to this task.
      while __owner_ and not identical __owner_ self:
        if is-non-critical and self.is-canceled_: throw CANCELED-ERROR
        if deadline and Time.monotonic-us >= deadline: throw DEADLINE-EXCEEDED-ERROR
        if timer: timer.arm deadline
        __waiting-tasks_.wait_ self
      // If the machine is lent to this task, then its state is being left, and the event
      //   comes too late.
      if __is-lent-to_ self and is-non-critical and self.is-canceled_: throw CANCELED-ERROR
      __owner_ = self
    finally:
      if timer: self.release-timer_ timer

  __release_ self/Task_ -> none:
    __owner_ = null
    // The common case: no task ever had to wait for this machine.
    if not __queues_: return
    if not __resume_ --state-changed: return
    // Otherwise, a task that calls the machine in a loop could starve the others.
    if self.critical-count_ == 0 and not identical self self.next-running_: yield-to-next_

  __waiting-tasks_ -> __Monitor__:
    if not __queues_: __queues_ = __Monitor__
    return __queues_

  /** Wakes the tasks that wait. Returns whether there were any. */
  __resume_ --state-changed/bool -> bool:
    queues := __queues_
    if not queues or not (queues.waiters-head_ or queues.await-head_): return false
    queues.resume_ --state-changed=state-changed
    return true

  /**
  Waits until the $condition is true.

  The machine handles other events in the meantime.
  The $condition may call methods of the machine, but must not change the state.
  */
  await [condition] -> none:
    __event_:
      if not __wait_ null Task_.current.deadline condition: throw DEADLINE-EXCEEDED-ERROR

  /**
  Variant of $(await [condition]).

  Returns whether the $condition was true before the $deadline was reached.
  */
  try-await --deadline/int? [condition] -> bool:
    return __event_: __wait_ null (__min-deadline_ deadline) condition

  /** Variant of $(await [condition]) for code in the $state. */
  __await-in_ state/__State__ [condition] -> none:
    __event_:
      if not __wait_ state Task_.current.deadline condition: throw DEADLINE-EXCEEDED-ERROR

  /** Variant of $(try-await --deadline [condition]) for code in the $state. */
  __try-await-in_ state/__State__ --deadline/int? [condition] -> bool:
    return __event_: __wait_ state (__min-deadline_ deadline) condition

  __min-deadline_ deadline/int? -> int?:
    task-deadline := Task_.current.deadline
    if not (deadline and task-deadline): return deadline or task-deadline
    return min deadline task-deadline

  /**
  Waits for the $condition. Must own the machine.

  Throws if the $state was left in the meantime, as its code can't continue then.
  */
  __wait_ state/__State__? deadline/int? [condition] -> bool:
    self := Task_.current
    is-non-critical ::= self.critical-count_ == 0
    timer/Timer_? := null
    is-first := true
    result := false
    try:
      while true:
        if is-non-critical and self.is-canceled_: throw CANCELED-ERROR
        if not __owner_ or identical __owner_ self:
          // The condition may call methods, and thus has to own the machine.
          __owner_ = self
          // The rest of the event would run in a different state.
          if __change_: throw "ALREADY_CHANGING_STATE"
          if state and not __is-active_ state: throw "STATE_CHANGED"
          if condition.call:
            result = true
            break
          if __change_: throw "ALREADY_CHANGING_STATE"
          __owner_ = null
          // What this event has done so far is visible to the others.
          __resume_ --state-changed=is-first
          is-first = false
          // The condition might have yielded.
          if is-non-critical and self.is-canceled_: throw CANCELED-ERROR
        if deadline:
          if Time.monotonic-us >= deadline: break
          if not timer: timer = self.acquire-timer_ __waiting-tasks_
          timer.arm deadline
        __waiting-tasks_.await_ self
    finally:
      if timer: self.release-timer_ timer
      // The rest of the event must own the machine, also after a timeout or a
      //   cancelation.
      while __owner_ and not identical __owner_ self: __waiting-tasks_.wait_ self
      __owner_ = self
    if not result and state and not __is-active_ state: throw "STATE_CHANGED"
    return result

  /** Enters the initial state. Called at the end of the constructor. */
  __start_ [create] -> none:
    self := Task_.current
    __acquire_ self
    is-started := false
    try:
      __become_ create.call
      __finish_ self
      is-started = true
    finally:
      if not is-started:
        // Nobody will be able to use this machine, so it must not keep any resources.
        if not identical __owner_ self: __acquire_ self
        change := __StateChange__ null
        __change_ = change
        __leave-until_ null change self
        __change_ = null
        __release_ self

  __become_ next/__State__ -> none:
    change := __change_
    if not change:
      __change_ = __StateChange__ next
    else if __is-lent-to_ Task_.current:
      // The code of `run` called a method, but another event was faster.
      throw "STATE_CHANGED"
    else if change.next_:
      throw "ALREADY_CHANGING_STATE"
    else:
      change.next_ = next

  /**
  Called for a `become` in the `run` code of the $state.

  Throws if another event was faster, so that the code can release what it wanted
    to pass on. Otherwise, the task owns the machine until the code is done.
  */
  __become-from-run_ state/__State__ [create] -> none:
    self := Task_.current
    // The code might be in a block that is called by a method of the machine.
    is-in-event := identical __owner_ self
    if not is-in-event: __acquire_ self
    is-success := false
    try:
      if __is-lent-to_ self or not __is-active_ state: throw "STATE_CHANGED"
      __become_ create.call
      is-success = true
    finally:
      if not (is-success or is-in-event or __is-lent-to_ self): __release_ self

  /**
  Changes the state.

  The change is completed in any case. The first exception of `enter` and `leave` is
    stored in the $change, which is the $__change_ of the machine.

  A state only costs time for what it has: the code of `enter` and `leave` protects
    itself (see $__enter-hook_ and $__leave-hook_), and only machines with `run` start
    tasks (see $__start-runs_).
  */
  __change-state_ change/__StateChange__ self/Task_ -> none:
    while next := change.next_:
      // Find the outer state that stays active.
      parent := next.__parent_
      common := parent
      while common and not __is-active_ common: common = common.__parent_
      // As `next_` is still set, a `become` is an error while leaving.
      __leave-until_ common change self
      change.next_ = null
      __state_ = next
      // The outer states that weren't active are entered first.
      if not identical parent common: __enter-from_ parent common
      next.__enter_
    __start-runs_

  __leave-until_ common/__State__? change/__StateChange__ self/Task_ -> none:
    while not identical __state_ common:
      state/__State__ := __state_
      run/__StateRun__? := state.__run-task_
      if run: run.stop_ change self
      state.__leave_
      __state_ = state.__parent_

  /** Enters the $state and its outer states, up to the state $common, which is active. */
  __enter-from_ state/__State__ common/__State__? -> none:
    parent := state.__parent_
    if not identical parent common: __enter-from_ parent common
    state.__enter_

  /**
  Runs the code of `enter`. The compiler puts the code of every `enter` into the $block.

  The exception of a failing `enter` is thrown when the change is complete.
  */
  __enter-hook_ [block] -> none:
    change := __change_
    next := change.next_
    // If `enter` fails, then its `become` doesn't count.
    if not (change.try_ block): change.next_ = next

  /**
  Runs the code of `leave`. The compiler puts the code of every `leave` into the $block.

  The cleanup must not be interrupted. Its exception is thrown when the change is
    complete.
  */
  __leave-hook_ [block] -> none:
    __change_.try_: critical-do --no-respect-deadline: block.call

  __is-active_ state/__State__ -> bool:
    current/__State__? := __state_
    while current:
      if identical current state: return true
      current = current.__parent_
    return false

  /**
  Starts the `run` code of all active states, unless it was already started.

  Only machines with a `run` have an override. Otherwise, a change of the state doesn't
    need to look for code to start.
  */
  __start-runs_ -> none:

  /** The implementation of $__start-runs_ for machines with `run`. */
  __start-existing-runs_ -> none:
    __change_.try_: __start-runs-from_ __state_

  __start-runs-from_ state/__State__? -> none:
    if not state: return
    __start-runs-from_ state.__parent_
    state.__start-run_ this

  __no-inner-state_ -> any:
    throw "NO_INNER_STATE"

/** A change of the state that isn't completed yet. */
class __StateChange__:
  // The new state. Null while the state is entered.
  next_/__State__? := ?
  lent-to_/Task_? := null
  cancels-self_/bool := false
  failure_/Exception_? := null

  constructor .next_:

  /** Runs the $block. Returns false and stores the exception if there was one. */
  try_ [block] -> bool:
    try:
      block.call
    finally: | is-exception exception |
      if is-exception:
        if not failure_: failure_ = exception
        return false
    return true

/** The super class of all states. The compiler overrides the methods. */
class __State__:
  /** The outer state. */
  __parent_ -> __State__?: return null

  // The code of `enter` and `leave`. See $__StateMachine__.__enter-hook_.
  __enter_ -> none:
  __leave_ -> none:

  __run_ -> none:
  __run-task_ -> __StateRun__?: return null
  __run-task_= task/__StateRun__ -> none:

  /**
  Starts the `run` code, unless it was already started.

  Only states with `run` have an override. Otherwise, $__StateRun__ isn't needed, and
    isn't part of the program.
  */
  __start-run_ machine/__StateMachine__ -> none:

  /** The implementation of $__start-run_ for states with `run`. */
  __start-existing-run_ machine/__StateMachine__ -> none:
    if not __run-task_: __run-task_ = __StateRun__ machine this

/** The task for the `run` code of a state. */
class __StateRun__:
  machine_/__StateMachine__ ::= ?
  state_/__State__ ::= ?
  task_/Task_? := null
  is-stopped_/bool := false
  is-done_/bool := false

  constructor .machine_ .state_:
    task_ = (task --name="State task":: run_) as Task_

  run_ -> none:
    self := Task_.current
    try:
      // The state might have been left before the task was started.
      if not is-stopped_: call_
    finally: | is-exception _ |
      is-done_ = true
      machine := machine_
      if machine.__is-lent-to_ self:
        // Wake the task that wants to leave the state.
        machine.__resume_ --state-changed
      else if identical machine.__owner_ self:
        // The code ended with a `become`.
        if is-exception: machine.__change_ = null
        machine.__finish_ self

  /** Cancels the code, and waits until its cleanup is done. */
  stop_ change/__StateChange__ self/Task_ -> none:
    if is-done_: return
    is-stopped_ = true
    if identical task_ self:
      // The code itself called a method that changes the state. It can only be canceled
      //   after that.
      change.cancels-self_ = true
      return
    // The cleanup may call the machine, although this event isn't finished.
    machine_.__owner_ = change.lent-to_ = task_
    task_.cancel
    while not is-done_: machine_.__waiting-tasks_.await_ self
    change.lent-to_ = null
    machine_.__owner_ = self

  call_ -> none:
    catch --unwind=(: not (it == "STATE_CHANGED" and is-stopped_)):
      state_.__run_
