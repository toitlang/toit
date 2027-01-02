// Copyright (C) 2018 Toitware ApS.
//
// This library is free software; you can redistribute it and/or
// modify it under the terms of the GNU Lesser General Public
// License as published by the Free Software Foundation; version
// 2.1 only.
//
// This library is distributed in the hope that it will be useful,
// but WITHOUT ANY WARRANTY; without even the implied warranty of
// MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the GNU
// Lesser General Public License for more details.
//
// The license can be found in the file `LICENSE` in the top level
// directory of this repository.

#include "interpreter.h"

#include "flags.h"
#include "heap_report.h"
#include "objects_inline.h"
#include "printing.h"
#include "process.h"
#include "scheduler.h"
#include "vm.h"

#include <atomic>
#include <cmath> // isnan, isinf
#include <unistd.h>

namespace toit {

Interpreter::Interpreter()
    : process_(null)
    , limit_(null)
    , base_(null)
    , sp_(null)
    , try_sp_(null)
    , watermark_(null) {}

void Interpreter::activate(Process* process) {
  process_ = process;
}

void Interpreter::deactivate() {
  process_ = null;
}

void Interpreter::preempt() {
  watermark_ = PREEMPTION_MARKER;
}

Method Interpreter::lookup_entry() {
  Method result = process_->entry();
  if (!result.is_valid()) FATAL("Cannot locate entry method for interpreter");
  return result;
}

Object** Interpreter::load_stack(Method* pending) {
  Stack* stack = process_->task()->stack();
  stack->transfer_to_interpreter(this);
  if (pending) {
    *pending = stack->pending_stack_check_method();
    stack->set_pending_stack_check_method(Method::invalid());
  }
  Object** watermark = watermark_;
  Object** new_watermark = limit_ + RESERVED_STACK_FOR_CALLS;
  while (true) {
    // Updates watermark unless preemption marker is set (will be set after preemption).
    if (watermark == PREEMPTION_MARKER) break;
    if (watermark_.compare_exchange_strong(watermark, new_watermark)) break;
  }
  return sp_;
}

void Interpreter::store_stack(Object** sp, Method pending) {
  if (sp != null) sp_ = sp;
  Stack* stack = process_->task()->stack();
  stack->transfer_from_interpreter(this);
  ASSERT(!stack->pending_stack_check_method().is_valid());
  if (pending.is_valid()) stack->set_pending_stack_check_method(pending);
  limit_ = null;
  base_ = null;
  sp_ = null;

  Object** watermark = watermark_;
  while (true) {
    if (watermark == PREEMPTION_MARKER) break;
    if (watermark_.compare_exchange_strong(watermark, null)) break;
  }
}

void Interpreter::prepare_task(Method entry, Instance* code) {
  push(code);
  static_assert(FRAME_SIZE == 2, "Unexpected frame size");
  push(reinterpret_cast<Object*>(entry.entry()));
  push(process_->program()->frame_marker());

  // Push the arguments to the faked call to 'task_transfer_'.
  push(process_->task());                     // Argument: to/Task
  push(process_->program()->false_object());  // Argument: detach_stack/bool

  static_assert(FRAME_SIZE == 2, "Unexpected frame size");
  push(reinterpret_cast<Object*>(entry.bcp_from_bci(LOAD_NULL_LENGTH)));
  push(process_->program()->frame_marker());
}

#ifdef TOIT_ESP32
static const int MAX_SYSTEM_ALLOCATION_RETRIES = 50;
static const int MAX_ALLOCATION_RETRIES = 20;
static const int ALLOCATION_RETRY_DELAY_US = 10 * 1000;
// The process stands still while it retries, and every retry runs a collection
// and the primitive again. Some primitives take long, so the number of retries
// isn't enough as a limit.
static const int64 MAX_ALLOCATION_RETRY_US = 250 * 1000;
// A heap report takes about 170 ms on the serial line.
static const int64 MIN_HEAP_REPORT_INTERVAL_US = 10 * 1000 * 1000;
#endif

Object** Interpreter::gc(
    Object** sp,
    bool malloc_failed,
    int& attempts,
    bool force_cross_process,
    const char* reason,
    int parameter1,
    int parameter2,
    bool has_fallback) {
  ASSERT(attempts >= 1 && attempts <= 3);  // Allocation attempts.
  if (attempts == 1) {
    allocation_retries_ = 0;
    allocation_retry_start_us_ = OS::get_monotonic_time();
  }
#ifdef TOIT_ESP32
  // The collections didn't help. Often the memory is only missing for a few
  // milliseconds, for example because network buffers wait for an
  // acknowledgement. An allocation failure can end the process, or, for the
  // system process, restart the device. Try for a while. The system process may
  // also use the memory that is reserved for native code. The other processes
  // may not: they would take the memory that the system process needs.
  if (attempts == 3) {
    bool is_system = VM::current()->scheduler()->is_boot_process(process_);
    int max_retries = is_system ? MAX_SYSTEM_ALLOCATION_RETRIES : MAX_ALLOCATION_RETRIES;
    // Waiting doesn't help if the process has reached its own limit.
    if (process_->object_heap()->failed_because_of_max_heap_size(malloc_failed)) max_retries = 0;
    if (!is_system) {
      int64 elapsed = OS::get_monotonic_time() - allocation_retry_start_us_;
      if (has_fallback || elapsed > MAX_ALLOCATION_RETRY_US) max_retries = 0;
    }
    if (allocation_retries_ < max_retries) {
      bool is_first = allocation_retries_ == 0;
      allocation_retries_++;
      if (is_system) process_->object_heap()->use_native_reserve();
      store_stack(sp);
      if (!is_first) usleep(ALLOCATION_RETRY_DELAY_US);
      // Once in a while also collect the garbage of the other processes.
      bool try_hard = allocation_retries_ % 10 == 0;
      VM::current()->scheduler()->gc(process_, malloc_failed, try_hard || force_cross_process);
      // Only the result of the next attempt counts.
      process_->object_heap()->set_last_allocation_result(ObjectHeap::ALLOCATION_SUCCESS);
      attempts = 2;  // The caller increments it, and ends up here again.
      return load_stack();
    }
  }
#endif
  if (attempts == 3) {
    static const int BUFFER_SIZE = 50;
    char buffer[BUFFER_SIZE];
    snprintf(buffer, BUFFER_SIZE, "out of memory in %s %d:%d", reason, parameter1, parameter2);
    buffer[BUFFER_SIZE - 1] = '\0';
    bool is_fatal = VM::current()->scheduler()->is_boot_process(process_) && !has_fallback;
    bool print_report = true;
#ifdef TOIT_ESP32
    // Processes can run in parallel on the two cores, but the worst case is an
    // additional report.
    static std::atomic<int64> last_report_us(-MIN_HEAP_REPORT_INTERVAL_US);
    int64 now = OS::get_monotonic_time();
    if (!is_fatal && now - last_report_us < MIN_HEAP_REPORT_INTERVAL_US) {
      print_report = false;
      printf("[toit] %s\n", buffer);
    } else {
      last_report_us = now;
    }
#endif
    if (print_report) OS::heap_summary_report(0, buffer, process_);
    if (is_fatal) {
      OS::out_of_memory("Out of memory in system process");
    }
    return sp;
  }
  store_stack(sp);
  VM::current()->scheduler()->gc(process_, malloc_failed, attempts > 1 || force_cross_process);
#ifdef TOIT_ESP32
  // Only the result of the next attempt counts for the check above.
  process_->object_heap()->set_last_allocation_result(ObjectHeap::ALLOCATION_SUCCESS);
#endif
  return load_stack();
}

void Interpreter::prepare_process() {
  load_stack();
  push(process_->task());

  Method entry = lookup_entry();
  static_assert(FRAME_SIZE == 2, "Unexpected frame size");
  push(reinterpret_cast<Object*>(entry.entry()));
  push(process_->program()->frame_marker());

  static_assert(FRAME_SIZE == 2, "Unexpected frame size");
  push(reinterpret_cast<Object*>(entry.entry()));
  push(process_->program()->frame_marker());

  store_stack();
}

// TODO(kasper): Share these definitions?
#define PUSH(o)            ({ Object* _o_ = o; *(--sp) = _o_; })
#define POP()              (*(sp++))
#define DROP(n)            ({ int _n_ = n; sp += _n_; })
#define STACK_AT(n)        ({ int _n_ = n; (*(sp + _n_)); })
#define STACK_AT_PUT(n, o) ({ int _n_ = n; Object* _o_ = o; *(sp + _n_) = _o_; })

Object** Interpreter::push_error(Object** sp, Object* type, const char* message) {
  Process* process = process_;
  PUSH(type);

  // Stack: Type, ...

  Smi* class_id = process->program()->exception_class_id();
  Instance* instance = process->object_heap()->allocate_instance(class_id);
  for (int attempts = 1; instance == null && attempts < 4; attempts++) {
    sp = gc(sp, false, attempts, false, "'pushing error'", Smi::value(class_id), 0, true);
    instance = process->object_heap()->allocate_instance(class_id);
  }
  process->object_heap()->leave_primitive();

  if (instance == null) {
    DROP(1);
    return push_out_of_memory_error(sp);
  }

  type = POP();
  PUSH(instance);
  PUSH(type);

  // Stack: Type, Instance, ...

  // Compute the size of the trace first, so that we only need memory for the trace itself.
  // Use a zero-length counting buffer rather than a stack buffer here so we don't pin
  // extra C stack space across the gc() / heap_summary_report() calls below.
  UnownedBuffer first(null, 0, ProgramOrientedEncoder::MAX_ERROR_SIZE);
  store_stack(sp);
  ProgramOrientedEncoder(process->program(), &first)
      .encode_error(STACK_AT(0), message, process->task()->stack());
  sp = load_stack();
  word size = first.size();

  if (!first.has_overflow()) {
    ASSERT(size <= ByteArray::max_internal_size_in_process());
    ByteArray* trace = process->allocate_byte_array(size);
    for (int attempts = 1; trace == null && attempts < 4; attempts++) {
      sp = gc(sp, false, attempts, false, "'pushing error'", Smi::value(class_id), 0, true);
      trace = process->allocate_byte_array(size);
    }
    process->object_heap()->leave_primitive();

    if (trace == null) {
      DROP(2);
      return push_out_of_memory_error(sp);
    }
    uint8* address = ByteArray::Bytes(trace).address();
    UnownedBuffer buffer(address, size);
    store_stack(sp);
    bool success = ProgramOrientedEncoder(process->program(), &buffer)
        .encode_error(STACK_AT(0), message, process->task()->stack());
    sp = load_stack();
    if (!success || buffer.size() != size) FATAL("error changed while it was encoded");
    PUSH(trace);
  } else {
    STACK_AT_PUT(0, process->program()->out_of_bounds());
    PUSH(process->null_object());
  }

  // Stack: Trace, Type, Instance, ...

  instance = Instance::cast(STACK_AT(2));
  instance->at_put(1, POP());  // Trace.
  instance->at_put(0, POP());  // Type.
  return sp;
}

Object** Interpreter::push_out_of_memory_error(Object** sp) {
  PUSH(process_->program()->out_of_memory_error());
  return sp;
}

Object** Interpreter::handle_stack_overflow(Object** sp, OverflowState* state, Method method) {
  if (watermark_ == PREEMPTION_MARKER) {
    // Reset the watermark now that we're handling the preemption.
    watermark_ = null;
    *state = OVERFLOW_PREEMPT;
    return sp;
  }

  Process* process = process_;
  word length = process->task()->stack()->length();
  word new_length = -1;
  if (length < Stack::max_length()) {
    word needed_space = method.max_height() + RESERVED_STACK_FOR_CALLS;
    word headroom = sp - limit_;
    ASSERT(headroom < needed_space);  // We shouldn't try to grow the stack otherwise.

    new_length = Utils::max(length + (length >> 1), (length - headroom) + needed_space);
    new_length = Utils::min(Stack::max_length(), new_length);
    word new_headroom = headroom + (new_length - length);
    if (new_headroom < needed_space) new_length = -1;  // Growing the stack will not give us enough space.
  }

  if (new_length < 0) {
    *state = OVERFLOW_EXCEPTION;
    Object* type = process->program()->stack_overflow();
    return push_error(sp, type, "");
  }

  Stack* new_stack = process->object_heap()->allocate_stack(new_length);

  // Garbage collect up to three times.
  for (int attempts = 1; new_stack == null && attempts < 4; attempts++) {
#ifdef TOIT_GC_LOGGING
    if (attempts == 3) {
      printf("[gc @ %p%s | 3rd time stack allocate failure % " PRIdPTR "->% " PRIdPTR "]\n",
          process, VM::current()->scheduler()->is_boot_process(process) ? "*" : " ",
          length, new_length);
    }
#endif
    sp = gc(sp, false, attempts, false, "'stack grow'", length, new_length);
    new_stack = process->object_heap()->allocate_stack(new_length);
  }
  process->object_heap()->leave_primitive();

  // Then check for out of memory.
  if (new_stack == null) {
    *state = OVERFLOW_EXCEPTION;
    return push_out_of_memory_error(sp);
  }

  store_stack(sp);
  process->task()->stack()->copy_to(new_stack);
  process->task()->set_stack(new_stack);
  sp = load_stack();
  *state = OVERFLOW_RESUME;
  return sp;
}

void Interpreter::trace(uint8* bcp) {
#ifdef TOIT_DEBUG
  auto program = process_->program();
  ConsolePrinter printer(program);
  printf("[%6d] ", program->absolute_bci_from_bcp(bcp));
  print_bytecode(&printer, bcp, 0);
  printf("\n");
  fflush(stdout);
#else
  UNIMPLEMENTED();
#endif
}

Object* Interpreter::float_op(Process* process, Object* a, Object* b, double_op* op) {
  word word_result = process->object_heap()->allocate_new_space(Double::allocation_size());
  if (!word_result) return NULL;
  HeapObject* result = HeapObject::from_address(word_result);
  Smi* header = HeapObject::cast(a)->header();
  result->_set_header(header);
  double d1 = Double::cast(a)->value();
  double d2 = Double::cast(b)->value();
  Double::cast(result)->_set_value(op(d1, d2));
  return result;
}

double double_add(double a, double b) { return a + b; }
double double_sub(double a, double b) { return a - b; }
double double_mul(double a, double b) { return a * b; }

} // namespace toit
