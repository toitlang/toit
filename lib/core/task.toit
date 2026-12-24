// Copyright (C) 2018 Toitware ApS. All rights reserved.
// Use of this source code is governed by an MIT-style license that can be
// found in the lib/LICENSE file.

import monitor
import ..system.services show ServiceManager_

// How many tasks are alive?
task-count_ := 0
// How many tasks are alive, but running in the background?
task-background_ := 0

/**
Returns the object for the current task.

Deprecated: Use $Task.current instead.
*/
task -> Task:
  return Task_.current

/**
Creates a new user task.

Calls $code in a new task.

If the $background flag is set, then the new task will not block termination.
  The $background task flag is passed on to sub-tasks.
*/
task code/Lambda --name/string="User task" --background/bool?=null -> Task:
  if background == null: background = Task_.current.background
  return create-task_ code name background

// Base API for creating and activating a task.
create-task_ code/Lambda name/string background/bool -> Task:
  new-task := task-new_ code
  new-task.name_ = name
  new-task.background_ = background
  new-task.initialize_
  // Activate the new task.
  new-task.previous-running_ = new-task.next-running_ = new-task
  new-task.resume_
  return new-task

/**
Voluntarily yields control of the CPU to other tasks.

# Advanced
The Toit programming language is cooperatively scheduled, so it is important
  to place yields in long running loops if other tasks should get an
  opportunity to run.
*/
yield:
  self := Task_.current
  if not identical self self.next-running_:
    // With other running tasks, an out-of-memory error of the message
    // processing is left to them (see Task_.suspend_), so that this task
    // still lets them run.
    process-messages_ --out-of-memory-error=false
    task-transfer-to_ self.next-running_ false
  else:
    process-messages_
    // The transfer to this task would do nothing. The messages may have
    // resumed other tasks, though.
    if not identical self self.next-running_:
      task-transfer-to_ self.next-running_ false

// ----------------------------------------------------------------------------

/**
A task.

Tasks represent a thread of running code.
Tasks are cooperative and thus must yield in order to allow other tasks to run.

Tasks are created by calling $(task code). They can either terminate by themselves
  (gracefully or with an exception) or by being canceled from the outside with
  $cancel.

See more on tasks at https://docs.toit.io/language/tasks.

If a task finishes with an exception it brings down the whole program.
*/
interface Task:
  /**
  Returns the current task.
  */
  static current -> Task:
    return Task_.current

  /**
  Runs the given $lambdas as a group of concurrent tasks.

  Returns the results of running the $lambdas as a $Map
    keyed by the lambda index. If the lambda at a given
    index did not return, the results map will not contain
    and entry for it. The results map is insertion ordered,
    so it is possible to tell which lambda returned first.

  If any of the $lambdas throws an exception, the exception is
    propagated to the caller of $Task.group which in
    return also throws.

  If $required is less than the number of $lambdas, the
    method returns when $required tasks have completed. If $required
    is equal to 0, the method returns immediately.

  # Examples
  ```
  results := Task.group [
    :: 42,
    :: 87,
  ]
  print results  // => {0: 42, 1: 87}.

  results = Task.group --required=1 [
    // Due to the required=1, this lambda will be aborted, once
    // the lambda returning 42 has finished.
    :: sleep --ms=1_000; 87,
    :: 42,
  ]
  print results  // => { 1: 42 }.
  ```
  */
  static group lambdas/List -> Map
      --required/int=lambdas.size:
    return (TaskGroup_ lambdas).run --required=required

  /**
  Cancels the task.

  If the task has `finally` clauses, those are executed.
  However, these must not yield, as the task won't run again. Use $critical-do to
  run code that must yield.
  */
  cancel -> none

  /** Whether this task is canceled. */
  is-canceled -> bool

  /**
  Returns the deadline for the task as a microsecond timestamp that can be
    compared against return values from $Time.monotonic-us.

  Returns null if the task has no deadline.
  */
  deadline -> int?

class TaskGroup_:
  lambdas_/List
  tasks_/Array_
  results_/Map
  signal_/monitor.Signal
  is-stopping_/bool := false
  is-canceled_/bool := false
  caught_/Exception_? := null
  terminated_/int := 0

  constructor .lambdas_:
    tasks_ = Array_ lambdas_.size
    results_ = {:}
    signal_ = monitor.Signal

  run --required/int -> Map:
    count ::= lambdas_.size
    if not (0 <= required <= count):
      throw "Bad Argument"

    if required == 0: return results_

    for index := 0; index < count; index++:
      tasks_[index] = task:: run-one_ index

      // We prefer giving the new tasks a chance to run eagerly,
      // so we yield here to start it up. In return, this makes
      // it possible that we get stopped before creating all the
      // tasks, so we deal with that by leaving the loop.
      yield
      if is-stopping_:
        // Count remaining tasks as eagerly terminated.
        terminated_ += count - index - 1
        break

    try:
      signal_.wait: is-stopping_ or terminated_ >= required
    finally:
      if terminated_ < count:
        // We're either stopping or we got the required results.
        // Make sure we're marked as stopping and cancel all
        // the tasks that are still live.
        is-stopping_ = true
        tasks_.do: if it: it.cancel
        // Wait until all tasks have terminated.
        critical-do --no-respect-deadline:
          // TODO(kasper): Consider letting the user control the timeout.
          with-timeout --ms=1_000: signal_.wait: terminated_ == count

    if caught_:
      rethrow caught_.value caught_.trace
    else if is-canceled_:
      Task.current.cancel
    return results_

  run-one_ index/int -> none:
    try:
      results_[index] = lambdas_[index].call
    finally: | is-exception exception |
      if Task.current.is-canceled:
        // If we get canceled after we decided to stop, we
        // avoid propagating the cancelation to the task
        // that invoked Task.group.
        if not is-stopping_:
          is-canceled_ = true
          is-stopping_ = true
      else if is-exception:
        // We prefer the first exception and that is the
        // one we propagate to the caller of Task.group.
        if not caught_: caught_ = exception
        is-stopping_ = true
      tasks_[index] = null
      terminated_++
      critical-do: signal_.raise
      return  // Stop the unwinding.

class Task_ implements Task:
  /**
  Same as $Task.current, but returns it as a $Task_ object instead.
  */
  static current/Task_? := null

  background -> bool:
    return background_

  operator == other:
    return other is Task_ and other.id_ == id_

  stringify:
    return "$name_<$(id_)@$(Process.current.id)>"

  with-deadline_ deadline [block]:
    assert: Task_.current == this
    if not deadline_ or deadline < deadline_:
      old-deadline := deadline_
      try:
        // Set inside the try, so the finally code always restores it (see
        // critical-do).
        deadline_ = deadline
        return block.call old-deadline
      finally:
        deadline_ = old-deadline
    else:
      return block.call deadline_

  deadline: return deadline_

  // Mark the task for cancellation, at the next idle operation.
  cancel -> none:
    is-canceled_ = true
    // Always notify: message processing can raise the critical count of a task
    // that entered a noncritical wait. The wait uses the critical state captured
    // before suspending to decide whether to throw for cancelation. A wait entered
    // in a critical region ignores cancelation and re-checks its condition.
    if monitor_: monitor_.notify_

  is-canceled -> bool: return is-canceled_

  id: return id_

  initialize_:
    is-canceled_ = false
    critical-count_ = 0
    state_ = STATE-SUSPENDED
    task-count_++
    if background_: task-background_++

  // Configures the main task. Called by __entry__main and __entry__spawn.
  initialize-entry-task_:
    assert: task-count_ == 0
    name_ = "Main task"
    background_ = false
    initialize_
    state_ = STATE-RUNNING
    previous-running_ = next-running_ = this

  evaluate_ [code] -> none:
    try:
      evaluate-and-trace_ code

      // Process messages now. We do this before we determine
      // if the process is done to allow new tasks to spin
      // up as part of the processing and impact the decision.
      // A message that can't be handled for lack of memory is kept
      // (process-messages_): this task is done, so the error doesn't
      // concern it, and the message is handled again by the other running
      // tasks or the loop below.
      evaluate-and-trace_:
        catch --unwind=(: not is-out-of-memory-error_ it): process-messages_

      // If no services are defined and only background tasks are
      // alive at this point, we terminate the process gracefully.
      task-count := task-count_ - 1
      task-background := task-background_
      if background_: task-background--
      if task-count == task-background and ServiceManager_.is-empty:
        __exit__ 0

      // We still have tasks left, so we need to update the counts
      // and process messages until some other running task can
      // take that responsibility over.
      task-count_ = task-count
      task-background_ = task-background
      while identical this previous-running_:
        // Sleeps until a message comes, unless a message is kept to be
        // handled again: then it is handled right away (an out-of-memory
        // error ends the process, as an uncaught exception does).
        if not deferred-message_: __yield__
        evaluate-and-trace_: process-messages_

      // Mark this task as terminated and unlink it from the
      // list of running tasks.
      state_ = STATE-TERMINATED
      next := unlink_
      task-transfer-to_ next true  // Never returns.

    finally:
      __exit__ 1

  /**
  Evaluates the $block and safely traces any exceptions.

  If evaluating the $block causes an exception, we let
    the unwinding continue, unless it is due to
    cancelation.
  */
  evaluate-and-trace_ [block] -> none:
    traced := false
    try:
      catch block
          --trace=:
            true
          --unwind=:
            // The --trace block is invoked before
            // the --unwind block, so we only get
            // here if tracing did not cause an
            // exception itself.
            traced = true
            true
    finally: | is-exception exception |
      // Release any acquired timer resource. We
      // probably do not need it going forward and
      // it will be re-acquired on demand.
      timer := timer_
      if timer:
        timer.close
        timer_ = null
      // Check if we need to consume any cancelation
      // errors and try to print a helpful message
      // if we failed to trace the exception in the
      // first attempt.
      if is-exception:
        value := exception.value
        if is-canceled_ and value == CANCELED-ERROR:
          return
        else if not traced:
          write-on-stdout_ "Uncaught exception: " false
          print_ value

  // Suspends this task, which must be the running one, and returns when it
  // has been resumed and runs again.
  //
  // Returns the kept message (deferred-message_) if handling it again resumed
  // this task, but ran out of memory again and left the error to the other
  // running tasks. The other tasks have then run once. A caller that has to
  // wait again must take the error if the message is still kept, see
  // __Monitor__.try-await_: the message would resume it again and again.
  // Returns null otherwise.
  suspend_ -> any:
    state_ = STATE-SUSPENDING
    while true:
      // With other running tasks, an out-of-memory error of the message
      // processing (a message that can't be decoded or handled for lack of
      // memory stays in the mailbox or is kept) is left to them: they
      // process the messages again when they yield or suspend, and they
      // may free memory. Thrown here, the error could make a task that
      // catches it and waits again spin without letting them run.
      process-messages_ --out-of-memory-error=(identical this previous-running_)
      // Check if we got resumed through the message processing.
      if state_ == STATE-RUNNING:
        if not deferred-message_ or identical this next-running_: return null
        // Handling a message can resume tasks and still run out of memory:
        // an RPC reply handler that leaves the monitor all callers wait in
        // resumes them all, whether or not their replies have come. If this
        // task returned without a transfer and had to wait again, the kept
        // message would resume it again, and the tasks the error was left
        // to would never run.
        // If the message was kept only now, another message (say, a timer's)
        // might have resumed this task: a wait that has nothing to do with
        // the kept message shouldn't fail for that.
        resumed-by := is-deferred-again_ ? deferred-message_ : null
        task-transfer-to_ next-running_ false
        return resumed-by
      // If this task not the only task left, we unlink it from
      // the linked list of running tasks, mark it suspended and
      // transfer to the next running task.
      if not identical this previous-running_:
        // Once unlinked, the task must not fail to transfer: it would run on
        // alone, and the others never again. The call needs stack. Usually
        // the message processing above needed more, but it returns at once
        // if messages are being processed already (a message handler
        // suspends). Then the same call, to this task and without effect,
        // checks that there is room while the task is still linked.
        if is-processing-messages_: task-transfer-to_ this false
        state_ = STATE-SUSPENDED
        task-transfer-to_ unlink_ false
        return null
      // This task is the only task left. We keep it in the
      // suspending state and tell the system to wake us up when
      // new messages arrive.
      __yield__

  resume_ -> none:
    // Link the task into the linked list of running tasks
    // at the very end of it.
    if state_ == STATE-SUSPENDED:
      current ::= Task_.current
      previous := current.previous-running_
      current.previous-running_ = this
      previous.next-running_ = this
      previous-running_ = previous
      next-running_ = current
    state_ = STATE-RUNNING

  unlink_:
    assert: not identical this previous-running_
    next := next-running_
    previous := previous-running_
    previous.next-running_ = next
    next.previous-running_ = previous
    next-running_ = previous-running_ = this
    return next

  // Acquiring a timer will reuse the first previously released timer if
  // available. We use a single element cache to avoid creating timer objects
  // repeatedly when it isn't necessary.
  acquire-timer_ monitor/__Monitor__ -> Timer_:
    timer := timer_
    if timer:
      timer_ = null
    else:
      timer = Timer_
    timer.set-target monitor
    return timer

  // Releasing a timer will make it available for reuse or close it if the
  // single element cache is already filled.
  release-timer_ timer/Timer_:
    existing := timer_
    if existing:
      timer.close
    else:
      timer.clear-target
      timer_ = timer

  // Task state initialized by the VM.
  id_ := null

  // Task state initialized by Toit code.
  name_ := null
  background_ := null

  // Deadline and cancelation support.
  deadline_ := null
  is-canceled_ := null
  critical-count_ := null

  // If the task is blocked in a monitor, this reference that monitor.
  monitor_ := null

  // All running tasks are chained together in a doubly linked list.
  next-running_ := null
  previous-running_ := null

  // Waiting tasks are chained together in a singly linked list.
  next-blocked_ := null

  // Timer used for all sleep operations on this task.
  timer_ := null

  static STATE-RUNNING    /int ::= 0
  static STATE-SUSPENDING /int ::= 1
  static STATE-SUSPENDED  /int ::= 2
  static STATE-TERMINATED /int ::= 3
  state_ := null  // TODO(kasper): Document this.

// ----------------------------------------------------------------------------

task-new_ lambda/Lambda -> Task_:
  #primitive.core.task-new

task-transfer-to_ to/Task_ detach-stack:
  #primitive.core.task-transfer: | task |
    // Successful transfers resume through this same primitive failure block,
    // but rejected transfers carry an error string, not the current task.
    if task is not Task_: throw task
    Task_.current = task
    return task
