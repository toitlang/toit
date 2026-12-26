// Copyright (C) 2018 Toitware ApS. All rights reserved.
// Use of this source code is governed by an MIT-style license that can be
// found in the lib/LICENSE file.

/** Exception throwing and handling. */

import system.trace show send-trace-message

/**
Assertion failed error.

Thrown when an assertion fails both by the 'assert:' language construct
  and by other assertion checking libraries.
*/
ASSERTION-FAILED-ERROR ::= "ASSERTION_FAILED"

/**
Cancelled error.

Thrown when a $task has been cancelled.
*/
CANCELED-ERROR ::= "CANCELED"
/**
Deadline exceeded error.

Thrown when a $with-timeout times out.
*/
DEADLINE-EXCEEDED-ERROR ::= "DEADLINE_EXCEEDED"


/**
Throws the given $exception.

Unwinds the stack of this task calling associated finally-blocks. By default,
  a task with an exception will print the stack trace and terminate the
  task.
The exception can also be caught with a $(catch [block]).
*/
throw exception/any -> none:
  trace ::= encode-error_ "EXCEPTION" "$exception"
  __throw__ (Exception_ exception trace)

/**
Rethrows the given $exception along with the $trace.

Works like $throw except it uses the given $trace rather than generating one
  at the throw point.

Used to rethrow a caught exception (see $(catch [--trace] [block])) as though
  it wasn't caught.
*/
rethrow exception/any trace/ByteArray? -> none:
  __throw__ (Exception_ exception trace)

/**
Marks code point as unreachable.

Must not be reached in the program.
*/
unreachable -> none:
  throw "Unreachable"

/**
Variant of $(catch [--trace] [--unwind] [block]).

If an exception is thrown during the $block call, then the trace is printed
  if the $trace is true (and the trace can otherwise be printed).

If an exception is thrown during the $block call, then unwinding continues if
  the $unwind is true.
*/
catch --trace/bool=false --unwind/bool=false [block]:
  // This doesn't use the variant with blocks. If the exception is OUT_OF_MEMORY
  // because the stack can't grow, then there isn't enough stack to call anything
  // here, and a new exception would escape from this function. Reading fields
  // doesn't need any stack.

  // To be able to let other tasks run if there isn't enough memory.
  if not Task_.current:  // Never true.
    reserve-stack_ 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0
  try:
    block.call
    return null
  finally: | is-exception exception |
    if is-exception:
      value ::= exception.value
      self := Task_.current
      // Don't catch the exception of a cancelation.
      if not (self.is-canceled_ and value == CANCELED-ERROR):
        if trace:
          stack ::= exception.trace
          if stack:
            exception.trace = null  // Avoid reporting the same stack trace multiple times.
            try:
              send-trace-message stack
            finally: | is-send-exception _ |
              // Printing the trace can run out of memory, too.
              if is-send-exception and not unwind and not self.is-canceled_: return value
        if not unwind:
          deadline := self.deadline_
          if deadline and Time.monotonic-us >= deadline: throw DEADLINE-EXCEEDED-ERROR
          // Without 'is-out-of-memory_', as there might not be enough stack for a call.
          if self.critical-count_ == 0 and
              (identical value "OUT_OF_MEMORY"
                or identical value "ALLOCATION_FAILED"
                or identical value "MALLOC_FAILED"):
            let-others-release-memory_
          return value

/**
Variant of $(catch [--trace] [--unwind] [block]).

If an exception is thrown during the $block call, then the trace is printed
  if the $trace is true (and the trace can otherwise be printed).
*/
catch --trace/bool=false [--unwind] [block]:
  return catch
    --trace=: trace
    --unwind=unwind
    block

/**
Variant of $(catch [--trace] [--unwind] [block]).

If an exception is thrown during the $block call, then unwinding continues if
  the $unwind is true.
*/
catch [--trace] --unwind/bool=false [block]:
  return catch
    --trace=trace
    --unwind=: unwind
    block

/**
Catches exceptions thrown in the given $block.

Returns null if the call to the $block completes without exception.

Returns the thrown exception if an exception is thrown during the call of the
  $block and $unwind returns a falsy value (see below).

The $trace block decides whether the trace should be printed in case an
  exception has been thrown. The $trace block is called with the thrown
  exception and the trace (`trace.call exception trace`) and should return
  a boolean. If the $trace call returns true, then the trace is
  printed. However, the trace can only be printed if there is a trace and
  this task hasn't been cancelled.

The $unwind block decides whether unwinding should continue in case of a
  caught exception. The $unwind block is called with the thrown exception and
  the trace (`unwind.call exception trace`) and should return a boolean
  value. If $unwind call returns true, then unwinding continues.
*/
catch [--trace] [--unwind] [block]:
  // To be able to let other tasks run if there isn't enough memory.
  if not Task_.current:  // Never true.
    reserve-stack_ 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0
  try:
    block.call
    return null
  finally: | is-exception exception |
    if is-exception:
      stack ::= exception.trace
      value ::= exception.value
      // If the task is unwinding due to cancelation, don't catch the exception and
      // don't print a stack trace; just unwind.
      self := Task_.current
      // Loading CANCELED-ERROR can allocate in unoptimized code. Avoid doing
      // that while handling an out-of-memory exception in a non-canceled task.
      is-canceled-unwind := self.is-canceled and value == CANCELED-ERROR
      if not is-canceled-unwind:
        if stack and trace.call value stack:
          exception.trace = null  // Avoid reporting the same stack trace multiple times.
          send-trace-message stack
        if not unwind.call value stack:
          deadline := self.deadline
          if deadline and Time.monotonic-us >= deadline: throw DEADLINE-EXCEEDED-ERROR
          if self.critical-count_ == 0 and is-out-of-memory_ value:
            let-others-release-memory_
          return value

/**
Whether the $exception is one that is thrown when there isn't enough memory.

Doesn't allocate.
*/
is-out-of-memory_ exception/any -> bool:
  // Without '==', as the exception can be an object with its own operator.
  return identical exception "OUT_OF_MEMORY"
      or identical exception "ALLOCATION_FAILED"
      or identical exception "MALLOC_FAILED"

// ----------------------------------------------------------------------------
// ----------------------------------------------------------------------------

// TODO(kasper): Instances of this class are exposed as arguments to finally
// blocks. We should probably make this public and turn it into something
// useful, but it might make sense to look into exception/error hierarchies
// first.
class Exception_:
  value/any ::= ?
  trace/ByteArray? := ?
  constructor .value .trace:

// Spontaneous entry points invoked by the interpreter when failure occurs at runtime.
// We use 'rethrow' to avoid extra frame in trace.
lookup-failure_ receiver selector-or-selector-offset:
  rethrow "LOOKUP_FAILED"
    encode-error_ "LOOKUP_FAILED"
      create-array_ selector-or-selector-offset (Object.class-id receiver) receiver

uninitialized-global-failure_ global-id:
  rethrow "UNINITIALIZED_GLOBAL"
    encode-error_ "UNINITIALIZED_GLOBAL" global-id

initialization-in-progress-failure_ global-id:
  rethrow "INITIALIZATION_IN_PROGRESS"
    encode-error_ "INITIALIZATION_IN_PROGRESS" global-id

program-failure_ bci:
  rethrow "INVALID_PROGRAM"
    encode-error_ "INVALID_PROGRAM" bci

/**
Signals an 'as' failure.
$id might be either:
- a class name of type $string
- an absolute BCI of the 'as' check.
*/
as-check-failure_ receiver id:
  rethrow "AS_CHECK_FAILED"
    encode-error_ "AS_CHECK_FAILED"
      create-array_ receiver id

serialization-failure_ id:
  rethrow "SERIALIZATION_FAILED"
    encode-error_ "SERIALIZATION_FAILED" id

primitive-lookup-failure_ module index:
  rethrow "PRIMITIVE_LOOKUP_FAILED"
    encode-error_ "PRIMITIVE_LOOKUP_FAILED" "Failed to find primitive $module:$index"

too-few-code-arguments-failure_ is-block expected provided bci:
  rethrow "CODE_INVOCATION_FAILED"
    encode-error_ "CODE_INVOCATION_FAILED"
        create-array_ is-block expected provided bci
