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

#pragma once

#include <atomic>

#include "objects.h"
#include "primitive.h"

#if defined(ESP32)
#include <esp_attr.h>
#endif

#if defined(ESP32) && defined(CONFIG_TOIT_INTERPRETER_IN_IRAM)
// We put the core interpreter functionality in the IRAM section to avoid
// spending time on re-reading the code from flash.
#define INTERPRETER_CORE IRAM_ATTR
#else
#define INTERPRETER_CORE
#endif

#if defined(ESP32) && defined(CONFIG_TOIT_INTERPRETER_HELPERS_IN_IRAM)
// We put the interpreter helper functions in the IRAM section to
// avoid spending time on re-reading the code from flash.
#define INTERPRETER_HELPER IRAM_ATTR
#else
#define INTERPRETER_HELPER
#endif

namespace toit {

class ProgramImage;

typedef double (double_op)(double a, double b);

class Interpreter {
 public:
  // Number of words that are pushed onto the stack whenever there is a call.
  static const int FRAME_SIZE = 2;

  // Layout for unwind-protect frames used in try-finally.
  static const int LINK_REASON_SLOT = 1;
  static const int LINK_TARGET_SLOT = 2;
  static const int LINK_RESULT_SLOT = 3;
  static const int UNWIND_REASON_WHEN_THROWING_EXCEPTION = -2;

  // Return values for the fast compare_to test for numbers.
  static const int COMPARE_FAILED = 0;
  // The succesful compare results are communicated in the low bits.
  static const int COMPARE_RESULT_MINUS_1 = 1;
  static const int COMPARE_RESULT_ZERO    = 2;
  static const int COMPARE_RESULT_PLUS_1  = 3;
  static const int COMPARE_RESULT_MASK    = 3;
  static const int COMPARE_RESULT_BIAS    = -2;

  // Special flag used to signal to the `min` function that lhs <= rhs,
  // but with the special rule that NaN < anything else.  This allows
  // `min` to efficiently propagate NaN.  (`max` automatically does this
  // without special code because NaN is the highest value in compare_to.)
  static const int COMPARE_FLAG_LESS_FOR_MIN       = 4;
  // Other returned comparison flags.
  static const int COMPARE_FLAG_STRICTLY_LESS      = 8;
  static const int COMPARE_FLAG_LESS_EQUAL         = 16;
  static const int COMPARE_FLAG_EQUAL              = 32;
  static const int COMPARE_FLAG_GREATER_EQUAL      = 64;
  static const int COMPARE_FLAG_STRICTLY_GREATER   = 128;

  static const int SIMPLE_LESS = COMPARE_RESULT_MINUS_1 | COMPARE_FLAG_STRICTLY_LESS | COMPARE_FLAG_LESS_EQUAL | COMPARE_FLAG_LESS_FOR_MIN;
  static const int SIMPLE_EQUAL = COMPARE_RESULT_ZERO | COMPARE_FLAG_LESS_EQUAL | COMPARE_FLAG_EQUAL | COMPARE_FLAG_GREATER_EQUAL;
  static const int SIMPLE_GREATER = COMPARE_RESULT_PLUS_1 | COMPARE_FLAG_STRICTLY_GREATER | COMPARE_FLAG_GREATER_EQUAL;

  class Result {
   public:
    enum State {
      PREEMPTED,
      YIELDED,
      TERMINATED,
      RESET,
      DEEP_SLEEP,
    };

    explicit Result(State state) : state_(state), value_(0) {}
    explicit Result(int64 value) : state_(TERMINATED), value_(value) {}
    Result(State state, int64 value) : state_(state), value_(value) {}

    State state() { return state_; }
    int64 value() { return value_; }

   private:
    State state_;
    int64 value_;
  };

  enum HashFindAction {
    kBail,
    kRestartBytecode,
    kReturnValue,
    kCallBlockThenRestartBytecode
  };

  Interpreter();

  Process* process() { return process_; }
  void activate(Process* process);
  void deactivate();

  // Garbage collection support.
  Object** gc(
      Object** sp,
      bool malloc_failed,
      int attempts,
      bool force_cross_process,
      const char* reason,
      int parameter1 = 0,
      int parameter2 = 0);

  // Boot the interpreter on the current process.
  void prepare_process();

  // Run the interpreter. Returns a result that indicates if the process was
  // terminated or stopped for other reasons.
  Result run() INTERPRETER_CORE;

  // Fast helpers for indexing and number comparisons.
  static bool fast_at(Process* process, Object* receiver, Object* args, bool is_put, Object** value, int depth = 0) INTERPRETER_HELPER;
  static bool fast_size(Process* process, Object* receiver, Smi** result) INTERPRETER_HELPER;
  static int compare_numbers(Object* lhs, Object* rhs) INTERPRETER_HELPER;
  static int compare_ints(int64 lhs, int64 rhs) INTERPRETER_HELPER;

  // Load stack info from process's stack.
  Object** load_stack(Method* pending = null);

  // Store stack into to process's stack.
  void store_stack(Object** sp = null, Method pending = Method::invalid());

  void prepare_task(Method entry, Instance* code);

  void preempt();
  uint8* preemption_method_header_bcp() const { return preemption_method_header_bcp_; }

  static bool are_smis(Object* a, Object* b);
  static bool are_floats(Object* a, Object* b);

 private:
  Object** const PREEMPTION_MARKER = reinterpret_cast<Object**>(UINTPTR_MAX);
  Process* process_;

  // Cached pointers into the stack object.
  Object** limit_;
  Object** base_;
  Object** sp_;
  Object** try_sp_;

  // Stack overflow handling.
  std::atomic<Object**> watermark_;

  // Preemption method.
  uint8* preemption_method_header_bcp_;

  void trace(uint8* bcp);
  Method lookup_entry();

  enum OverflowState {
    OVERFLOW_RESUME,
    OVERFLOW_PREEMPT,
    OVERFLOW_EXCEPTION,
  };

  Object** handle_stack_overflow(Object** sp, OverflowState* state, Method target);

  Object** push_error(Object** sp, Object* type, const char* message);
  Object** push_out_of_memory_error(Object** sp);

  Object* hash_do(Program* program, Object* current, Object* backing, int step, Object* block, Object** entry_return, bool check_block = true) INTERPRETER_HELPER;
  Object** hash_find(Object** sp, Program* program, HashFindAction* action_return, Method* block_return, Object** result_return) INTERPRETER_HELPER;

  inline bool is_true_value(Program* program, Object* value) const;

  inline bool typecheck_class(Program* program, Object* value, int class_index, bool is_nullable) const;
  inline bool typecheck_interface(Program* program, Object* value, int interface_selector_index, bool is_nullable) const;

  bool is_stack_empty() const {
    return sp_ == base_;
  }

  void push(Object* object) {
    ASSERT(sp_ > limit_);
    *(--sp_) = object;
  }

  Object** from_block(Smi* block) const {
    return base_ - (Smi::value(block) - BLOCK_SALT);
  }

  Smi* to_block(Object** pointer) const {
    return Smi::from(base_ - pointer + BLOCK_SALT);
  }

  static Object* float_op(Process* process, Object* a, Object* b, double_op* op);


  friend class Stack;
  friend class NativeRuntime;

  // The rest is implemented by the engine that runs the code. Executables
  // that only run bytecodes have the bytecode loop in interpreter_run.cc.
  // Executables with native code have the native engine in
  // interpreter_native.cc, which runs the native programs, and runs the
  // bytecodes of other programs with the bytecode loop, if the executable
  // has it. Run above is also part of it.

  // The return address that processes and tasks start from.
  Object* start_address(uint8* bcp);

  // The bytecode loop. Executables without it have a stub that fails.
  Result run_bytecodes() INTERPRETER_CORE;

 public:
  // Whether the executable has the bytecode loop, so it can run programs
  // that aren't native code.
  static bool has_bytecodes();

  // Whether the executable can run the given program.
  static bool can_run(Program* program);

  // The bci that stack traces show for a return address in a frame. The one
  // for bytecodes is a weak default in objects.cc, because the compiler also
  // walks stacks.
  static int return_bci(Program* program, uint8* return_address);

  // The bci of the method that a process is preempted in. Only the scheduler
  // needs it, so it doesn't have a default.
  static int method_bci(Program* program, uint8* method_header);

  // The image of a program that is spawned from a snapshot. It is invalid if
  // the engine can't run the program, or if the snapshot is malformed.
  static ProgramImage spawn_image(const uint8* id, const uint8* snapshot, word length);
};

// We push the exception and two elements for the unwinding implementation
// on the stack when we handle stack overflows. This is in addition to the
// extra frame information we store for the call, because those are not
// reflected in the max-height of the called method. We do not keep track
// of where in a method we might do a call, so we conservatively assume
// that it will happen at max-height and reserve space for that.
const int RESERVED_STACK_FOR_CALLS = Interpreter::FRAME_SIZE + 3;

class ProcessRunner {
 public:
  virtual Interpreter::Result run() = 0;
  virtual void set_process(Process* process) = 0;
  // Called at the end of the destructor of the process. May delete the runner.
  virtual void on_process_deleted() = 0;
};

double double_add(double a, double b);
double double_sub(double a, double b);
double double_mul(double a, double b);

} // namespace toit
