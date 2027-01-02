// Copyright (C) 2018 Toitware ApS. All rights reserved.
// Use of this source code is governed by an MIT-style license that can be
// found in the lib/LICENSE file.

/**
Synchronization primitives for coordinating and communicating between tasks.
Note that these monitors are not suitable for interprocess or network
  communication.  They are only for tasks within one process.
*/

// TODO(kasper): Update importers to use ResourceState from the core
// library instead.
export ResourceState_

/**
Mutual exclusion monitor.

Used to ensure mutual exclusion of calls to blocks.

# Inheritance
This class must not be extended.
*/
monitor Mutex:
  /**
  Calls the given $block exclusively.
  Other calls to this method are blocked until this method has returned.
  */
  do [block]: return block.call

/**
A latch that allows one task to wait until a value (object) has been provided
  by another task.

# Inheritance
This class must not be extended.
*/
monitor Latch:
  static STATE-UNSET_         ::= 0
  static STATE-HAS-VALUE_     ::= 1
  static STATE-HAS-EXCEPTION_ ::= 2

  state_ / int := STATE-UNSET_
  value_ := null

  /**
  Receives the value.

  This method blocks until the value is available. If the value
    is an exception, it is thrown.
  May be called multiple times.
  */
  get -> any:
    await: state_ != STATE-UNSET_
    value := value_
    if state_ == STATE-HAS-EXCEPTION_:
      if value is not Exception_: throw value
      rethrow value.value value.trace
    return value

  /**
  Sets the $value of the latch.

  Calling this method unblocks any task that is blocked in the $get method of
    the same instance, sending the $value to it.
  Future calls to $get return immediately and use this $value.
  If $exception is true, the $value is thrown in the task that calls
    the $get method.
  */
  set value/any --exception/bool=false -> none:
    value_ = value
    state_ = exception ? STATE-HAS-EXCEPTION_ : STATE-HAS-VALUE_

  /**
  Variant of $set that never yields.

  It can be used in a cleanup when there isn't any memory left: it doesn't allocate,
    and it needs less stack.
  */
  set-without-yield_ value/any --exception/bool -> none:
    value_ = value
    state_ = exception ? STATE-HAS-EXCEPTION_ : STATE-HAS-VALUE_
    resume_ --state-changed

  /** Whether this latch has already a value or an exception set. */
  has-value -> bool:
    return state_ != STATE-UNSET_

/**
A semaphore synchronization primitive.

# Inheritance
This class must not be extended.
*/
monitor Semaphore:
  count_ /int := ?
  limit_ /int?

  /**
  Constructs a semaphore with an initial $count and an optional $limit.

  When the $limit is reached, further attempts to increment the
    counter using $up are ignored and leaves the counter unchanged.
  */
  constructor --count/int=0 --limit/int?=null:
    if count < 0: throw "INVALID_ARGUMENT"
    if limit and (limit < 1 or count > limit): throw "INVALID_ARGUMENT"
    limit_ = limit
    count_ = count

  /**
  Increments an internal counter.

  Originally called the V operation.
  */
  up -> none:
    count := count_
    limit := limit_
    if limit and count >= limit: return
    count_ = count + 1

  /**
  Decrements an internal counter.
  This method blocks until the counter is non-zero.

  Originally called the P operation.
  */
  down -> none:
    await: count_ > 0
    count_--

  /** The current count of the semaphore. */
  count -> int:
    return count_

/**
A signal synchronization primitive.

# Inheritance
This class must not be extended.
*/
monitor Signal:
  waiters_ /int := 0
  current_ /int := 0
  awaited_ /int := 0
  // Tickets up to this one were raised by a call to $raise without a maximum.
  raised-all_ /int := 0
  // The tickets after current_ whose tasks don't wait anymore.
  abandoned_ /Set? := null

  /**
  Waits until the signal has been raised.

  Raises that occur before $wait has been called are not taken into
    account, so care must be taken to avoid losing information.
  */
  wait -> none:
    wait_: true

  /**
  Waits until the given $condition returns true.

  The $condition is evaluated on entry.

  This task is blocked until the $condition returns true.

  The condition is re-evaluated (on this task) whenever the signal has been raised.
  */
  wait [condition] -> none:
    if condition.call: return
    wait_ condition

  /**
  Raises the signal and unblocks the tasks that are already waiting.

  If $max is provided and not null, no more than $max tasks are
    woken up in the order in which they started waiting (FIFO).
    The most common use case is to wake waiters up one at a time.
  */
  raise --max/int?=null -> none:
    if max:
      if max < 1: throw "INVALID_ARGUMENT"
      raise-max_ max
    else:
      current_ = awaited_
      raised-all_ = awaited_
      abandoned_ = null

  raise-max_ max/int -> none:
    while max > 0 and current_ < awaited_:
      current_++
      if abandoned_ and abandoned_.contains current_:
        abandoned_.remove current_
      else:
        max--

  // If a task was canceled or timed out, then $raise must not count it as a
  // task that was woken up.
  abandon_ ticket/int -> none:
    if ticket <= current_:
      // This task had been chosen by a call to $raise with a maximum. Choose another one.
      if ticket > raised-all_: raise-max_ 1
      return
    if ticket != awaited_:
      if not abandoned_: abandoned_ = {}
      abandoned_.add ticket
      return
    // Take back the ticket. Also take back abandoned tickets that are now last, so
    // that their number is limited by the number of waiting tasks.
    awaited_--
    while abandoned_ and awaited_ > current_ and abandoned_.contains awaited_:
      abandoned_.remove awaited_
      awaited_--

  // Helper method for condition waiting.
  wait_ [condition] -> none:
    waiters_++
    ticket := null
    try:
      while true:
        ticket = awaited_ + 1
        awaited_ = ticket
        await: current_ >= ticket
        // The ticket has been used.
        ticket = null
        if condition.call: return
    finally:
      if waiters_-- == 1:
        // No other task is waiting for this signal to be raised,
        // so it is safe to reset the counters. This helps avoid
        // the ever increasing counter issue that may lead to poor
        // performance in (very) extreme cases.
        current_ = awaited_ = raised-all_ = 0
        abandoned_ = null
      else if ticket:
        abandon_ ticket

/**
A synchronization gate.

The gate can be open or closed. When a task tries to $enter, it waits
  until the gate is open.
*/
class Gate:
  signal_ /Signal ::= Signal
  locked_ /bool := ?

  /**
  Constructs a new gate.

  If $unlocked is true, starts with the gate open.
  */
  constructor --unlocked/bool=false:
    locked_ = not unlocked

  /**
  Unlocks the gate, allowing tasks to enter.

  Does nothing if the gate is already unlocked.
  */
  unlock -> none:
    if not is-locked: return
    locked_ = false
    signal_.raise

  /**
  Lockes the gate.

  Any task that is trying to $enter will block until the gate is opened again.
  */
  lock:
    locked_ = true

  /**
  Enters the gate.

  This method blocks until the gate is open.
  */
  enter -> none:
    signal_.wait: is-unlocked

  /**
  Whether the gate is unlocked.
  */
  is-unlocked -> bool: return not locked_

  /**
  Whether the gate is locked.
  */
  is-locked -> bool: return locked_

/**
A one-way communication channel between tasks.
Multiple messages (objects) can be sent, and the capacity indicates how many
  unreceived message it can buffer.

# Inheritance
This class must not be extended.
*/
monitor Channel:
  buffer_ ::= ?
  start_ := 0
  size_ := 0

  /** Constructs a channel with a buffer of the given $capacity. */
  constructor capacity:
    if capacity <= 0: throw "INVALID_ARGUMENT"
    buffer_ = List capacity

  /**
  Sends a message with the $value on the channel.
  This operation may block if the buffer capacity has been reached. In that
    case, this task waits until another task calls $receive.
  If there are tasks blocked waiting for a value (with $receive), then one of
    them is woken up and receives the $value.
  */
  send value/any -> none:
    await: size_ < buffer_.size
    index := (start_ + size_) % buffer_.size
    buffer_[index] = value
    size_++

  /**
  Sends a message with the result of calling the given $block.
  This operation may block if the buffer capacity has been reached. In that
    case, this task waits until another task calls $receive. The block is
    only called when the channel has the capacity to buffer a message.
  If there are tasks blocked waiting for a value (with $receive), then one of
    them is woken up and receives the sent value.
  */
  send [block] -> none:
    await: size_ < buffer_.size
    index := (start_ + size_) % buffer_.size
    buffer_[index] = block.call
    size_++

  /**
  Tries to send a message with the $value on the channel. This operation never blocks.
  If there are tasks blocked waiting for a value (with $receive), then one of
    them is woken up and receives the $value.

  Returns true if the message was successfully delivered to the channel. Returns false
    if the channel is full and the message was not delivered
  */
  try-send value/any -> bool:
    if size_ >= buffer_.size: return false
    index := (start_ + size_) % buffer_.size
    buffer_[index] = value
    size_++
    return true

  /**
  Receives a message from the channel.
  If no message is ready, and $blocking is true (the default), blocks until
    another tasks sends a message through $send.
  If no message is ready, and $blocking is false, returns null.
  If multiple tasks are blocked waiting for a new value, then a $send call only
    unblocks one waiting task.
  The order in which waiting tasks are unblocked is unspecified.
  */
  receive --blocking/bool=true -> any:
    if not blocking and size_ == 0: return null
    await: size_ > 0
    value := buffer_[start_]
    // Transfer ownership to the receiver instead of retaining the consumed
    // value until this ring slot is reused.
    buffer_[start_] = null
    start_ = (start_ + 1) % buffer_.size
    size_--
    return value

  /**
  The capacity of the channel.
  */
  capacity -> int: return buffer_.size

  /**
  The amount of messages that are currently queued in the channel.
  */
  size -> int: return size_

/**
A two-way communication channel between tasks with replies to each message.
  Multiple messages (objects) can be sent, but only one can be in flight at a
  time.

# Inheritance
This class must not be extended.
*/
monitor Mailbox:
  static STATE-READY_    / int ::= 0
  static STATE-SENT_     / int ::= 1
  static STATE-RECEIVED_ / int ::= 2
  static STATE-REPLIED_  / int ::= 3
  // The message was received, but its sender doesn't wait for the reply anymore.
  static STATE-ABANDONED_ / int ::= 4

  state_ / int := STATE-READY_
  message_ / any := null

  /**
  Sends the $message to another task.

  This operation blocks until the other task replies.

  If this task is canceled or times out before the message was received, then the
    message is withdrawn. If it was already received, then the reply is ignored.
    Other tasks can send their messages once the reply has been given.
  */
  send message/any -> any:
    await: state_ == STATE-READY_
    state_ = STATE-SENT_
    message_ = message
    try:
      await: state_ == STATE-REPLIED_
      return message_
    finally:
      state_ = state_ == STATE-RECEIVED_ ? STATE-ABANDONED_ : STATE-READY_
      message_ = null

  /**
  Receives a message from another task.
  This operation blocks until the other task sends a message.
  This task must respond to the message, using $reply. Failure to do so leads
    to indefinitely blocked tasks.
  */
  receive -> any:
    await: state_ == STATE-SENT_
    result := message_
    state_ = STATE-RECEIVED_
    message_ = null
    return result

  /**
  Replies to the other task with a reply message (object).
  This unblocks the other task, which is waiting in $send.
  */
  reply message/any -> none:
    if state_ == STATE-ABANDONED_:
      state_ = STATE-READY_
      return
    if state_ != STATE-RECEIVED_: throw "No message received"
    state_ = STATE-REPLIED_
    message_ = message
