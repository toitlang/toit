// Copyright (C) 2026 Toit contributors.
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

// Everything here depends on tail calls. Clang guarantees them, and for
// GCC we have to make sure that the optimization is on.
#if defined(__GNUC__) && !defined(__clang__)
#pragma GCC optimize ("optimize-sibling-calls")
#endif

#include "native.h"

#include "native_abi_source.h"
#include "snapshot.h"
#include "uuid.h"
#include "third_party/dartino/gc_metadata.h"

#include "bytecodes.h"
#include "flags.h"
#include "primitive.h"
#include "scheduler.h"
#include "vm.h"

#include <math.h>

namespace toit {

// The runtime always sees the whole stack in memory. Generated code
// spills the top of the stack before it calls us, and this is the way back.
#undef PUSH
#undef POP
#undef DROP
#undef STACK_AT
#undef STACK_AT_PUT
#define PUSH(o)            ({ Object* _o_ = (o); *(--sp) = _o_; })
#define POP()              (*(sp++))
#define DROP(n)            (sp += (n))
#define STACK_AT(n)        (*(sp + (n)))
#define STACK_AT_PUT(n, o) ({ Object* _o_ = (o); *(sp + (n)) = _o_; })
#pragma GCC diagnostic ignored "-Wunused-value"
#define GO(target, x_, y_)                                                                   \
  do {                                                                                       \
    Object* _top_ = POP();                                                                   \
    NATIVE_TAIL reinterpret_cast<NativeFn>(target)(sp, c, x_, y_, _top_);                    \
  } while (false)

// An executable has the native code of the system program and of its other
// programs. Firmware can have the native code of many containers.
// ATTENTION: tools/firmware/native.toit checks this limit too. If it changes, then
// MAX-NATIVE-PROGRAMS_ must be updated.
static const int MAX_REGISTERED_PROGRAMS = 32;
static const NativeProgram* registered_programs[MAX_REGISTERED_PROGRAMS];
static int registered_count = 0;

// Returns the place in the dispatch table for calling the selector on the
// receiver, or -1 if it doesn't have the method. The rows of the table overlap,
// so the slot has to be for the right selector.
static int dispatch_index(NativeContext* c, Object* receiver, word offset) {
  Program* program = c->program;
  Smi* class_id = is_smi(receiver) ? program->smi_class_id() : HeapObject::cast(receiver)->class_id();
  word index = Smi::value(class_id) + offset;
  const NativeProgram* native = c->native;
  if (index >= native->dispatch_length || native->selectors[index] != offset) return -1;
  return index;
}

const NativeProgram* NativeRuntime::registered_program(bool is_system) {
  for (int i = 0; i < registered_count; i++) {
    const NativeProgram* program = registered_programs[i];
    // The code of containers that run from firmware has no image. They are
    // started by the system program, and found by the uuid of their image.
    if (program->image_size == 0) continue;
    if (program->is_system == is_system) return program;
  }
  return null;
}

#ifndef TOIT_NATIVE_EMBEDDED

ProgramImage NativeRuntime::load_image(const NativeProgram* program) {
  // The image has one word of relocation bits for each chunk of words.
  int image_words = program->image_size / WORD_SIZE;
  int chunks = (image_words + ImageOutputStream::CHUNK_SIZE - 1) / ImageOutputStream::CHUNK_SIZE;
  int relocated_size = (image_words - chunks) * WORD_SIZE;
  auto memory = _new ProtectableAlignedMemory(relocated_size, TOIT_PAGE_SIZE);
  ProgramImage image(memory);
  ImageOutputStream output(image);
  const word* stored = reinterpret_cast<const word*>(program->image);
  word zeros[ImageOutputStream::CHUNK_SIZE] = { 0 };
  int position = 0;
  for (int i = 0; i < program->image_range_count; i++) {
    int skipped = program->image_ranges[i * 2];
    int read = program->image_ranges[i * 2 + 1];
    for (int j = 0; j < skipped + read; j++) {
      int size = Utils::min(ImageOutputStream::CHUNK_SIZE, image_words - position);
      if (j < skipped) {
        output.write(zeros, size);
      } else {
        output.write(stored, size);
        stored += size;
      }
      position += size;
    }
  }
  while (position < image_words) {
    int size = Utils::min(ImageOutputStream::CHUNK_SIZE, image_words - position);
    output.write(zeros, size);
    position += size;
  }
  memory->mark_read_only();
  return image;
}

ProgramImage NativeRuntime::load_image_with_id(const uint8* id) {
  for (int i = 0; i < registered_count; i++) {
    if (memcmp(registered_programs[i]->uuid, id, UUID_SIZE) == 0) return load_image(registered_programs[i]);
  }
  return ProgramImage::invalid();
}

#endif  // TOIT_NATIVE_EMBEDDED

static Interpreter::Result& result_of(NativeContext* c) {
  return *reinterpret_cast<Interpreter::Result*>(c->result);
}

int NativeRuntime::register_program(const NativeProgram* program) {
  // The generated code only knows about what is in native_abi.h.
  static_assert(Object::SMI_TAG_SIZE == NATIVE_SMI_TAG_SIZE, "smi tag");
  static_assert(Object::HEAP_TAG == NATIVE_HEAP_TAG, "heap tag");
  static_assert(Object::NON_SMI_TAG_MASK == NATIVE_NON_SMI_TAG_MASK, "non-smi tag");
  static_assert(static_cast<int>(HeapObject::CLASS_TAG_MASK) == NATIVE_CLASS_TAG_MASK, "class tag");
  static_assert(HeapObject::CLASS_TAG_OFFSET == 0, "class tag");
  static_assert(HeapObject::CLASS_ID_OFFSET == NATIVE_CLASS_ID_OFFSET, "class id");
  static_assert(HeapObject::HEADER_OFFSET == 0, "header");
  static_assert(Object::MARKED_TAG == NATIVE_FRAME_MARKER_VALUE, "frame marker");
  static_assert(Double::SIZE == NATIVE_DOUBLE_SIZE, "double size");
  static_assert(Double::VALUE_OFFSET == WORD_SIZE, "double value");
  static_assert(String::SENTINEL == NATIVE_STRING_LENGTH_SENTINEL, "string sentinel");
  static_assert(String::INTERNAL_LENGTH_OFFSET == WORD_SIZE + WORD_SIZE / 2, "string length");
  static_assert(String::INTERNAL_HEADER_SIZE == 2 * WORD_SIZE, "string content");
  static_assert(INSTANCE_TAG == NATIVE_INSTANCE_TAG, "instance tag");
  static_assert(DOUBLE_TAG == NATIVE_DOUBLE_TAG, "double tag");
  static_assert(ARRAY_TAG == NATIVE_ARRAY_TAG, "array tag");
  static_assert(Array::HEADER_SIZE == 2 * WORD_SIZE, "array");
  static_assert(Array::ARRAYLET_SIZE == NATIVE_ARRAYLET_SIZE, "arraylets");
  static_assert(Instance::LARGE_ARRAY_VECTOR_INDEX == 1, "large array");
  static_assert(Instance::LIST_ARRAY_INDEX == 0, "list");
  static_assert(Instance::LIST_SIZE_INDEX == 1, "list");
  static_assert(LargeInteger::VALUE_OFFSET == WORD_SIZE, "large integer");
  static_assert(GcMetadata::CARD_SIZE_LOG_2 == NATIVE_CARD_SIZE_LOG_2, "card size");
  static_assert(GcMetadata::NEW_SPACE_POINTERS == NATIVE_NEW_SPACE_POINTERS, "cards");
  static_assert(sizeof(std::atomic<Object**>) == sizeof(Object**), "watermark");
  static_assert(Instance::HEADER_SIZE == WORD_SIZE, "instance");
  static_assert(BLOCK_SALT == NATIVE_BLOCK_SALT, "block salt");
  if (program->abi != NATIVE_ABI) {
    FATAL("Native code was generated for a different version of the runtime");
  }
  if (registered_count == MAX_REGISTERED_PROGRAMS) FATAL("Too many native programs");
  registered_programs[registered_count++] = program;
  return 0;
}

// Returns the native code for the program or null if it doesn't have any.
// The image of a native program has the uuid of the program it was compiled
// from, and its bytecodes are only the headers of the methods. Interpreted
// programs from the same snapshot have the same uuid, but not the same
// bytecodes, so the length tells them apart.
static const NativeProgram* native_program_for(Program* program) {
  for (int i = 0; i < registered_count; i++) {
    const NativeProgram* candidate = registered_programs[i];
    if (memcmp(candidate->uuid, program->snapshot_uuid(), UUID_SIZE) == 0 &&
        candidate->bytecodes_length == program->bytecodes.length()) {
      return candidate;
    }
  }
  return null;
}

bool is_native_program(Program* program) {
  return native_program_for(program) != null;
}

// The compiler has replaced the code of the methods with their original
// ids. Everything outside the program uses those to find names and positions.
static int original_bci(uint8* header) {
  return Utils::read_unaligned_uint32(header + Method::entry_offset()) + Method::entry_offset();
}

NativeFn NativeRuntime::find_entry(const NativeProgram* native, int bci) {
  word index = native_record_index(bci);
  word offset = bci - Method::entry_offset() - index * native_record_size();
  NativeFn result = nullptr;
  if (0 <= index && index < native->code_count) {
    if (offset == 0) {
      result = native_code_at(&native->code[index]);
    } else if (offset == LOAD_NULL_LENGTH) {
      result = native_code_at(native->task_start);
    }
  }
  if (result == nullptr) FATAL("no native code at %d", bci);
  return result;
}

// Processes and tasks are set up with the addresses they start from
// and that entry methods return to, so native code never sees bytecodes.
Object* NativeRuntime::start_address(Program* program, uint8* bcp) {
  const NativeProgram* native = native_program_for(program);
  if (native == null) return reinterpret_cast<Object*>(bcp);
  int bci = program->absolute_bci_from_bcp(bcp);
  return reinterpret_cast<Object*>(find_entry(native, bci));
}

// Translates the addresses found in frames on the stack to
// the bcis the interpreter would have found in the same frames.
int NativeRuntime::return_bci(Program* program, uint8* address) {
  const NativeProgram* native = native_program_for(program);
  if (native == null) return program->absolute_bci_from_bcp(address);
  NativeFn fn = reinterpret_cast<NativeFn>(address);
  // Stack traces are rare and it's the size of the tables that matters.
  const uint8* deltas = native->return_deltas;
  int bci = 0;
  for (int i = 0; i < native->return_count; i++) {
    int shift = 0;
    uint8 byte;
    do {
      byte = *deltas++;
      bci += (byte & 0x7f) << shift;
      shift += 7;
    } while ((byte & 0x80) != 0);
    const int32* offset = &native->returns[i];
    if (reinterpret_cast<intptr_t>(offset) + *offset == reinterpret_cast<intptr_t>(fn)) return bci;
  }
  for (int i = 0; i < native->code_count; i++) {
    if (native_code_at(&native->code[i]) != fn) continue;
    uint8* header = program->bytecodes.data() + i * native_record_size();
    // The targets of non-local branches have no original id.
    if (static_cast<int32>(Utils::read_unaligned_uint32(header + Method::entry_offset())) < 0) return -1;
    return original_bci(header);
  }
  return -1;
}

// Returns the original id of a method.
int NativeRuntime::method_bci(Program* program, uint8* header) {
  if (native_program_for(program) == null) return program->absolute_bci_from_bcp(header);
  return original_bci(header) - Method::entry_offset();
}

bool NativeRuntime::run(Interpreter* interpreter, void* result) {
  Process* process = interpreter->process_;
  Program* program = process->program();
  const NativeProgram* native = native_program_for(program);
  if (native == null) return false;
  NativeContext context = {
    .interpreter = interpreter,
    .process = process,
    .program = program,
    .native = native,
    .null_object = program->null_object(),
    .true_object = program->true_object(),
    .false_object = program->false_object(),
    .frame_marker = reinterpret_cast<Object*>(NATIVE_FRAME_MARKER_VALUE),
    .literals = program->literals.array(),
    .globals = process->object_heap()->global_variables(),
    .watermark = reinterpret_cast<Object***>(&interpreter->watermark_),
    .base = &interpreter->base_,
    .try_sp = &interpreter->try_sp_,
    .remembered_set_bias = GcMetadata::remembered_set_bias(),
    .allocation_top = process->object_heap()->new_space()->top_address(),
    .allocation_limit = process->object_heap()->new_space()->limit_address(),
    .chunk_end_sentinel = reinterpret_cast<uintptr_t>(chunk_end_sentinel()),
    .double_header = Smi::from((Smi::value(program->double_class_id()) << HeapObject::CLASS_ID_OFFSET) | DOUBLE_TAG),
    .lazy_initializer_class_id = static_cast<unsigned>(Smi::value(program->lazy_initializer_class_id())),
    .large_array_class_id = static_cast<int>(Smi::value(program->large_array_class_id())),
    .result = result,
  };
  result_of(&context) = Interpreter::Result(Interpreter::Result::PREEMPTED);
  interpreter->preemption_method_header_bcp_ = null;
  Object** sp = interpreter->load_stack();
  DROP(1);  // Frame marker.
  Object* address = POP();
  Object* top = POP();
  reinterpret_cast<NativeFn>(address)(sp, &context, null, 0, top);
  return true;
}

#define CALL(target)                                                  \
  do {                                                                \
    Method _target_ = (target);                                       \
    PUSH(reinterpret_cast<Object*>(x));                               \
    PUSH(c->frame_marker);                                            \
    int _bci_ = c->program->absolute_bci_from_bcp(_target_.entry());  \
    GO(find_entry(c->native, _bci_), null, 0);                           \
  } while (false)

#define CONTINUE() GO(x, null, 0)

// GCC gives up on tail calls in functions that have locals that have their
// address taken, and the runtime has to tail call to not use up the C stack.
// That's why these helpers are separate functions that cannot be inlined.
#define TAIL_SAFE_HELPER __attribute__((noinline))

NativeRuntime::OverflowResult TAIL_SAFE_HELPER NativeRuntime::handle_overflow(NativeContext* c, Object** sp, Method target) {
  Interpreter::OverflowState state;
  sp = c->interpreter->handle_stack_overflow(sp, &state, target);
  return { sp, state };
}

void NativeRuntime::stack_overflow(NATIVE_PARAMS) {
  Interpreter* interpreter = c->interpreter;
  Method target(c->program->bytecodes, y);
  // The generated code doesn't pass the address, because there is
  // a check in every method and the failures are rare.
  x = reinterpret_cast<void*>(find_entry(c->native, c->program->absolute_bci_from_bcp(target.entry())));
  OverflowResult overflow = handle_overflow(c, sp, target);
  sp = overflow.sp;
  switch (overflow.state) {
    case Interpreter::OVERFLOW_RESUME:
      // Enter the method again, so we get the check done again.
      CONTINUE();
    case Interpreter::OVERFLOW_PREEMPT:
      interpreter->preemption_method_header_bcp_ = target.header_bcp();
      PUSH(reinterpret_cast<Object*>(x));
      PUSH(c->frame_marker);
      interpreter->store_stack(sp);
      result_of(c) = Interpreter::Result(Interpreter::Result::PREEMPTED);
      return;
    case Interpreter::OVERFLOW_EXCEPTION:
      break;
  }
  NATIVE_TAIL throw_exception(sp, c, null, 0, null);
}

// The loop of an intrinsic is over before it has called its block, so nothing
// has looked at how many arguments the block takes. The bytecodes always do that
// first, and continue after the intrinsic if there are too many. The loop has
// pushed the block and the address of the code after the intrinsic.
static void check_loop_block(NATIVE_PARAMS) {
  Method method(c->program->bytecodes, y >> 8);
  void* after = POP();
  DROP(1);
  if (method.arity() > 2) GO(after, null, 0);
  PUSH(c->null_object);  // The loop drops the result of the block.
  CONTINUE();
}

// Blocks ignore the arguments they don't need. The generated code has the
// method id and the number of arguments in y.
void NativeRuntime::block_arguments(NATIVE_PARAMS) {
  if ((y & 0xff) == NATIVE_CHECK_LOOP_BLOCK) NATIVE_TAIL check_loop_block(NATIVE_ARGS);
  Method method(c->program->bytecodes, y >> 8);
  word extra = (y & 0xff) - method.arity();
  if (extra < 0) NATIVE_TAIL block_failure(NATIVE_ARGS);
  DROP(extra);
  CALL(method);
}

void NativeRuntime::block_failure(NATIVE_PARAMS) {
  if ((y & 0xff) == NATIVE_CHECK_LOOP_BLOCK) NATIVE_TAIL check_loop_block(NATIVE_ARGS);
  // The generated code has the method id and the number of arguments in y.
  Method method(c->program->bytecodes, y >> 8);
  word arguments = y & 0xff;
  PUSH(c->true_object);
  PUSH(Smi::from(method.arity()));
  PUSH(Smi::from(arguments));
  PUSH(Smi::from(original_bci(method.header_bcp())));
  NATIVE_TAIL code_failure(sp, c, x, y, null);
}

void NativeRuntime::preempt(NATIVE_PARAMS) {
  Interpreter* interpreter = c->interpreter;
  interpreter->watermark_ = null;
  uint8* entry = c->program->bcp_from_absolute_bci(y);
  interpreter->preemption_method_header_bcp_ = Method::header_from_entry(entry);
  PUSH(reinterpret_cast<Object*>(x));
  PUSH(c->frame_marker);
  interpreter->store_stack(sp);
  result_of(c) = Interpreter::Result(Interpreter::Result::PREEMPTED);
}

void NativeRuntime::primitive(NATIVE_PARAMS) {
  Interpreter* interpreter = c->interpreter;
  Process* process = c->process;
  Program* program = c->program;
  // Generated code knows the primitive. The numbers are just for reporting.
  int arity = y & 0xff;
  int module = (y >> 8) & 0xff;
  int index = y >> 16;
  if (Flags::preempt_a_lot) interpreter->preempt();
  auto function = reinterpret_cast<Primitive::Entry*>(t);
  const int parameter_offset = Interpreter::FRAME_SIZE;

  interpreter->sp_ = sp;
  Object* result = function(process, sp + parameter_offset + arity - 1);
  sp = interpreter->sp_;

  for (int attempts = 1; true; attempts++) {
    if (!Primitive::is_error(result)) {
      DROP(1);  // Frame marker.
      Object* address = POP();
      DROP(arity);
      PUSH(result);
      process->object_heap()->leave_primitive();
      GO(address, null, 0);
    }
    if (result == missing_primitive()) {
      PUSH(Smi::from(module));
      PUSH(Smi::from(index));
      NATIVE_TAIL primitive_failure(sp, c, x, 0, null);
    }
    result = Primitive::unmark_from_error(program, result);
    bool malloc_failed = (result == program->malloc_failed());
    bool allocation_failed = (result == program->allocation_failed());
    bool force_cross_process = false;
    if (result == program->cross_process_gc()) {
      force_cross_process = true;
      malloc_failed = true;
    } else if (!(malloc_failed || allocation_failed)) {
      break;
    }

    if (attempts > 3) {
      sp = interpreter->push_error(sp, result, "");
      NATIVE_TAIL throw_exception(sp, c, null, 0, null);
    }

    sp = interpreter->gc(sp, malloc_failed, attempts, force_cross_process, "primitive", module, index);
    interpreter->sp_ = sp;
    result = function(process, sp + parameter_offset + arity - 1);
    sp = interpreter->sp_;
  }

  // The primitive failed, so we continue with the code that follows it.
  PUSH(result);
  process->object_heap()->leave_primitive();
  CONTINUE();
}

void NativeRuntime::throw_exception(NATIVE_PARAMS) {
  // The exception is already at the top of the stack.
  PUSH(to_block(c, c->interpreter->base_));
  PUSH(Smi::from(Interpreter::UNWIND_REASON_WHEN_THROWING_EXCEPTION));
  NATIVE_TAIL unwind(sp, c, x, y, null);
}

void NativeRuntime::unwind(NATIVE_PARAMS) {
  Interpreter* interpreter = c->interpreter;
  Object* tos = POP();
  word tos_value = Smi::value(tos);
  if (tos_value == -1) {
    // Leaving the try/finally normally.
    DROP(2);
    CONTINUE();
  }

  Object** target_sp = from_block(c, POP());
  Object* result_or_height_diff = POP();

  if (target_sp > interpreter->try_sp_) {
    // Continue as if the try-block had returned. The unwind bytecode
    // at the end of the finally code picks it up from here.
    int block_pointer_slot = 1;
    sp = interpreter->try_sp_ - block_pointer_slot - Interpreter::FRAME_SIZE;
    int link_offset = interpreter->try_sp_ - sp;
    STACK_AT_PUT(link_offset + 1, tos);
    STACK_AT_PUT(link_offset + 2, to_block(c, target_sp));
    STACK_AT_PUT(link_offset + 3, result_or_height_diff);
    DROP(1);  // Frame marker.
    Object* address = POP();
    GO(address, null, 0);
  } else if (tos_value == Interpreter::UNWIND_REASON_WHEN_THROWING_EXCEPTION || (tos_value & 1) == 0) {
    // An exception or a non-local return.
    word arity = (tos_value == Interpreter::UNWIND_REASON_WHEN_THROWING_EXCEPTION) ? 0 : tos_value >> 1;
    sp = target_sp;
    Object* frame_marker = POP();
    if (frame_marker != c->frame_marker) {
      FATAL("Threw exception before entering last-chance catch clause");
    }
    Object* address = POP();
    DROP(arity);
    PUSH(result_or_height_diff);
    GO(address, null, 0);
  } else {
    // A non-local branch.
    int bci = tos_value >> 1;
    sp = target_sp;
    DROP(Smi::value(result_or_height_diff));
    GO(find_entry(c->native, bci), null, 0);
  }
}

void NativeRuntime::non_local_return(NATIVE_PARAMS) {
  word arity = y >> 16;
  word height = y & 0xffff;
  Object* block = POP();
  Object* result = POP();
  Object** target_sp = from_block(c, block) + height + 1;
  PUSH(result);
  PUSH(to_block(c, target_sp));
  PUSH(Smi::from(arity << 1));
  NATIVE_TAIL unwind(sp, c, x, 0, null);
}

void NativeRuntime::non_local_branch(NATIVE_PARAMS) {
  // The target is given by the bci in x; the height difference is in y.
  word bci = reinterpret_cast<word>(x);
  Object* block = POP();
  Object** target_sp = from_block(c, block);
  PUSH(Smi::from(y));
  PUSH(to_block(c, target_sp));
  PUSH(Smi::from((bci << 1) | 1));
  NATIVE_TAIL unwind(sp, c, null, 0, null);
}

void NativeRuntime::allocate(NATIVE_PARAMS) {
  Interpreter* interpreter = c->interpreter;
  Process* process = c->process;
  Smi* class_index = Smi::from(y);
  Object* result = process->object_heap()->allocate_instance(class_index);
  for (int attempts = 1; result == null && attempts < 4; attempts++) {
    sp = interpreter->gc(sp, false, attempts, false, "'allocate instance'", y);
    result = process->object_heap()->allocate_instance(class_index);
  }
  process->object_heap()->leave_primitive();
  if (result == null) {
    sp = interpreter->push_error(sp, c->program->allocation_failed(), "");
    NATIVE_TAIL throw_exception(sp, c, null, 0, null);
  }
  PUSH(result);
  if (Flags::gc_a_lot) {
    sp = interpreter->gc(sp, false, 1, false, "'gc a lot'");
    process->object_heap()->leave_primitive();
  }
  if (Flags::preempt_a_lot) interpreter->preempt();
  CONTINUE();
}

Object* TAIL_SAFE_HELPER NativeRuntime::binary_result(NativeContext* c, Object* a0, Object* a1, int bytecode) {
  Program* program = c->program;
  Opcode opcode = static_cast<Opcode>(bytecode);
  Object* result = null;
  bool smis = native_are_smis(a0, a1);
  word i0 = smis ? Smi::value(a0) : 0;
  word i1 = smis ? Smi::value(a1) : 0;

  auto relational = [&](bool smi_result, int flag) {
    if (smis) {
      result = program->boolean(smi_result);
    } else if (int compared = Interpreter::compare_numbers(a0, a1)) {
      result = program->boolean((compared & flag) != 0);
    }
  };

  bool floats = native_are_doubles(a0, a1);
  double d0 = floats ? native_double_value(a0) : 0.0;
  double d1 = floats ? native_double_value(a1) : 0.0;

  // If there is no room for the result, the method for the operation makes room.
  auto floating = [&](double value) {
    if (floats && !native_box_double(c, value, &result)) {
      result = c->process->object_heap()->allocate_double(value);
    }
  };

  switch (opcode) {
    case INVOKE_EQ:
      if (a0 == a1) {
        result = program->boolean(!(is_double(a0) && isnan(Double::cast(a0)->value())));
      } else if (a0 == c->null_object || a1 == c->null_object) {
        result = c->false_object;
      } else {
        relational(i0 == i1, Interpreter::COMPARE_FLAG_EQUAL);
      }
      break;
    case INVOKE_LT:
      relational(i0 < i1, Interpreter::COMPARE_FLAG_STRICTLY_LESS);
      break;
    case INVOKE_LTE:
      relational(i0 <= i1, Interpreter::COMPARE_FLAG_LESS_EQUAL);
      break;
    case INVOKE_GT:
      relational(i0 > i1, Interpreter::COMPARE_FLAG_STRICTLY_GREATER);
      break;
    case INVOKE_GTE:
      relational(i0 >= i1, Interpreter::COMPARE_FLAG_GREATER_EQUAL);
      break;
    case INVOKE_BIT_OR:
      if (smis) result = Smi::from(i0 | i1);
      break;
    case INVOKE_BIT_XOR:
      if (smis) result = Smi::from(i0 ^ i1);
      break;
    case INVOKE_BIT_AND:
      if (smis) result = Smi::from(i0 & i1);
      break;
    case INVOKE_DIV:
      if (!smis) {
        floating(d0 / d1);
      } else if (i1 == -1) {
        // Negating the smallest smi doesn't fit in a smi.
        native_sub(Smi::zero(), a0, &result);
      } else {
        native_div(a0, a1, &result);
      }
      break;
    case INVOKE_MOD:
      if (smis) native_mod(a0, a1, &result);
      break;
    case INVOKE_ADD:
      if (!(smis && native_add(a0, a1, &result))) floating(d0 + d1);
      break;
    case INVOKE_SUB:
      if (!(smis && native_sub(a0, a1, &result))) floating(d0 - d1);
      break;
    case INVOKE_MUL:
      if (!(smis && native_mul(a0, a1, &result))) floating(d0 * d1);
      break;
    case INVOKE_BIT_SHL:
      if (smis) native_shl(a0, a1, &result);
      break;
    case INVOKE_BIT_SHR:
      if (smis) native_shr(a0, a1, &result);
      break;
    case INVOKE_BIT_USHR:
      if (smis) native_ushr(a0, a1, &result);
      break;
    default:
      UNREACHABLE();
  }
  return result;
}

void NativeRuntime::binary(NATIVE_PARAMS) {
  Opcode opcode = static_cast<Opcode>(y);
  Object* result = binary_result(c, STACK_AT(1), STACK_AT(0), opcode);
  if (result != null) {
    STACK_AT_PUT(1, result);
    DROP(1);
    CONTINUE();
  }
  y = c->program->invoke_bytecode_offset(opcode) << 8 | 1;
  NATIVE_TAIL virtual_fallback(NATIVE_ARGS);
}

NativeRuntime::ValueResult TAIL_SAFE_HELPER NativeRuntime::at_result(NativeContext* c, Object* receiver, Object* index, Object* value, bool is_put) {
  bool is_done = Interpreter::fast_at(c->process, receiver, index, is_put, &value);
  return { value, is_done };
}

NativeRuntime::ValueResult TAIL_SAFE_HELPER NativeRuntime::size_result(NativeContext* c, Object* receiver) {
  Smi* result = null;
  bool is_done = Interpreter::fast_size(c->process, receiver, &result);
  return { result, is_done };
}

void NativeRuntime::at(NATIVE_PARAMS) {
  ValueResult result = at_result(c, STACK_AT(1), STACK_AT(0), null, false);
  if (result.is_done) {
    STACK_AT_PUT(1, result.value);
    DROP(1);
    CONTINUE();
  }
  y = c->program->invoke_bytecode_offset(INVOKE_AT) << 8 | 1;
  NATIVE_TAIL virtual_fallback(NATIVE_ARGS);
}

void NativeRuntime::at_put(NATIVE_PARAMS) {
  ValueResult result = at_result(c, STACK_AT(2), STACK_AT(1), STACK_AT(0), true);
  if (result.is_done) {
    STACK_AT_PUT(2, result.value);
    DROP(2);
    CONTINUE();
  }
  y = c->program->invoke_bytecode_offset(INVOKE_AT_PUT) << 8 | 2;
  NATIVE_TAIL virtual_fallback(NATIVE_ARGS);
}

void NativeRuntime::size(NATIVE_PARAMS) {
  ValueResult result = size_result(c, STACK_AT(0));
  if (result.is_done) {
    STACK_AT_PUT(0, result.value);
    CONTINUE();
  }
  y = y << 8;
  NATIVE_TAIL virtual_fallback(NATIVE_ARGS);
}

// The selector offset is in the upper bits of y and the
// stack offset of the receiver is in the lower 8 bits.
void NativeRuntime::virtual_fallback(NATIVE_PARAMS) {
  word offset = y >> 8;
  Object* receiver = STACK_AT(y & 0xff);
  int index = dispatch_index(c, receiver, offset);
  if (index >= 0) {
    // The compiler leaves out the methods that it knows are never called.
    if (c->native->dispatch_table[index] == virtual_missing) {
      FATAL("no native code for the method with selector offset %d", static_cast<int>(offset));
    }
    GO(c->native->dispatch_table[index], x, y);
  }
  PUSH(receiver);
  PUSH(Smi::from(offset));
  CALL(c->program->lookup_failure());
}

// Virtual calls don't know whether there is a method in the slot they jump to,
// so they never spill the top of the stack. The methods of other classes check
// that they are the right one and spill it if they aren't. The empty slots
// have to do the same.
void NativeRuntime::virtual_missing(NATIVE_PARAMS) {
  PUSH(t);
  NATIVE_TAIL virtual_fallback(NATIVE_ARGS);
}

// The value is on the stack and the bci to report is in y.
void NativeRuntime::as_failure(NATIVE_PARAMS) {
  PUSH(Smi::from(y));
  CALL(c->program->as_check_failure());
}

void NativeRuntime::code_failure(NATIVE_PARAMS) {
  CALL(c->program->code_failure());
}

// The bci to report is in y. It is 0 if we don't know it.
void NativeRuntime::program_failure(NATIVE_PARAMS) {
  PUSH(Smi::from(y));
  CALL(c->program->program_failure());
}

void NativeRuntime::primitive_failure(NATIVE_PARAMS) {
  CALL(c->program->primitive_lookup_failure());
}

// The number of arguments on the stack is in y. The address in x is only for the
// stack traces of failures.
void NativeRuntime::lambda_tail(NATIVE_PARAMS) {
  Program* program = c->program;
  word bci_offset = y;
  Instance* receiver = Instance::cast(STACK_AT(bci_offset + Interpreter::FRAME_SIZE));
  Method target(program->bytecodes, Smi::value(receiver->at(0)));
  int captured_size = 1;
  Object* argument = receiver->at(1);
  if (is_array(argument)) captured_size = Array::cast(argument)->length();
  // The program can store anything in the fields of the lambda, and a mismatch
  // would make the code below drop the wrong number of stack slots.
  if (captured_size != target.captured_count()) NATIVE_TAIL program_failure(sp, c, x, 0, null);
  int user_arity = target.arity() - captured_size;
  if (bci_offset < user_arity) {
    PUSH(c->false_object);  // It's not a block.
    PUSH(Smi::from(user_arity));
    PUSH(Smi::from(bci_offset));
    PUSH(Smi::from(original_bci(target.header_bcp())));
    NATIVE_TAIL code_failure(NATIVE_ARGS);
  }
  DROP(1);  // Frame marker.
  x = reinterpret_cast<void*>(POP());
  // Get rid of the receiver and the arguments that are too many.
  word extra = bci_offset - user_arity;
  for (word i = bci_offset; i > extra; i--) STACK_AT_PUT(i, STACK_AT(i - 1));
  DROP(extra + 1);
  if (is_array(argument)) {
    Array* arguments = Array::cast(argument);
    for (int i = 0; i < captured_size; i++) PUSH(arguments->at(i));
  } else {
    PUSH(argument);
  }
  CALL(target);
}

// The height is in the lower 16 bits of y and the arity is in the upper bits.
void NativeRuntime::initializer_tail(NATIVE_PARAMS) {
  Program* program = c->program;
  word height = (y & 0xffff) - 1;
  word outer_arity = y >> 16;
  Object* method_id = POP();
  Method target(program->bytecodes, Smi::value(method_id));
  word call_arity = target.arity();
  if (call_arity != 0) {
    PUSH(Smi::from(0));
    CALL(program->program_failure());
  }
  x = reinterpret_cast<void*>(STACK_AT(height + 1));
  DROP(height + Interpreter::FRAME_SIZE + outer_arity);
  CALL(target);
}

void NativeRuntime::load_global_dynamic(NATIVE_PARAMS) {
  word index = Smi::value(POP());
  if (!(0 <= index && index < c->program->global_variables.length())) {
    NATIVE_TAIL program_failure(NATIVE_ARGS);
  }
  PUSH(c->globals[index]);
  CONTINUE();
}

void NativeRuntime::store_global_dynamic(NATIVE_PARAMS) {
  Object* value = POP();
  word index = Smi::value(POP());
  if (!(0 <= index && index < c->program->global_variables.length())) {
    NATIVE_TAIL program_failure(NATIVE_ARGS);
  }
  c->globals[index] = value;
  CONTINUE();
}

void NativeRuntime::halt(NATIVE_PARAMS) {
  Interpreter* interpreter = c->interpreter;
  if (y == 0) {
    // Push a return value for when we resume from yield.
    PUSH(Smi::from(91));
    PUSH(reinterpret_cast<Object*>(x));
    PUSH(c->frame_marker);
    interpreter->store_stack(sp);
    result_of(c) = Interpreter::Result(Interpreter::Result::YIELDED);
  } else if (y == 1) {
    int exit_value = Smi::value(POP());
    PUSH(reinterpret_cast<Object*>(x));
    PUSH(c->frame_marker);
    interpreter->store_stack(sp);
    result_of(c) = Interpreter::Result(exit_value);
  } else if (y == 2) {
    Object* duration = POP();
    int64 value = 0;
    if (is_smi(duration)) {
      value = Smi::value(duration);
    } else if (is_large_integer(duration)) {
      value = LargeInteger::cast(duration)->value();
    } else {
      FATAL("Cannot handle non-numeric deep sleep argument");
    }
    PUSH(reinterpret_cast<Object*>(x));
    PUSH(c->frame_marker);
    interpreter->store_stack(sp);
    result_of(c) = Interpreter::Result(Interpreter::Result::DEEP_SLEEP, value);
  } else {
    PUSH(reinterpret_cast<Object*>(x));
    PUSH(c->frame_marker);
    interpreter->store_stack(sp);
    result_of(c) = Interpreter::Result(Interpreter::Result::RESET);
  }
}

NativeRuntime::HashDoResult TAIL_SAFE_HELPER NativeRuntime::hash_do_step(
    NativeContext* c, Object* current, Object* backing, word step, Object* block) {
  Object* entry = null;
  Object* result = c->interpreter->hash_do(c->program, current, backing, step, block, &entry, false);
  return { result, entry };
}

// This runs each time the block returns, like the bytecode does in the
// interpreter. Maps always pass the key and the value to the block, and it
// drops the value if it doesn't take it.
void NativeRuntime::hash_do(NATIVE_PARAMS) {
  enum { BLOCK, REVERSED, STEP, COLLECTION, NUMBER_OF_ARGUMENTS };
  Program* program = c->program;
  DROP(1);  // Drop last result of calling the block (or initial discardable value).
  int parameter_offset = 1 + Interpreter::FRAME_SIZE;
  Instance* collection = Instance::cast(STACK_AT(parameter_offset + COLLECTION));
  Object* backing = collection->at(Instance::MAP_BACKING_INDEX);
  int step = Smi::value(STACK_AT(parameter_offset + STEP));
  if (program->true_object() == STACK_AT(parameter_offset + REVERSED)) step = -step;
  Object* block = STACK_AT(parameter_offset + BLOCK);
  HashDoResult found = hash_do_step(c, STACK_AT(0), backing, step, block);
  Object* result = found.result;
  if (is_smi(result) && Smi::value(result) < 0) {
    // Negative Smi means call the block.
    word index = -(Smi::value(result) + 1);
    STACK_AT_PUT(0, Smi::from(index));
    PUSH(block);
    PUSH(found.entry);
    word arguments = 2;
    if ((step & 1) == 0) {
      // Only fails if the backing was corrupted.
      ValueResult value = at_result(c, backing, Smi::from(index + 1), null, false);
      PUSH(value.is_done ? value.value : program->null_object());
      arguments = 3;
    }
    GO(*from_block(c, block), x, arguments);
  }
  // Return from the method, just like primitives do.
  DROP(1);
  DROP(1);  // Frame marker.
  NativeFn next = reinterpret_cast<NativeFn>(POP());
  DROP(NUMBER_OF_ARGUMENTS - 1);
  STACK_AT_PUT(0, result);
  GO(next, null, 0);
}

void NativeRuntime::pending_exception(NATIVE_PARAMS) {
  NATIVE_TAIL throw_exception(c->interpreter->sp_, c, null, 0, null);
}

static int64 int_value(Object* value) {
  return is_smi(value) ? Smi::value(value) : LargeInteger::cast(value)->value();
}

Object** NativeRuntime::int_arithmetic(Object** sp, NativeContext* c, int opcode) {
  Interpreter* interpreter = c->interpreter;
  uint64 left = int_value(STACK_AT(1));
  uint64 right = int_value(STACK_AT(0));
  DROP(2);
  // Integers wrap around, which only works on unsigned integers in C++.
  int64 value;
  switch (static_cast<Opcode>(opcode)) {
    case INVOKE_ADD: value = left + right; break;
    case INVOKE_SUB: value = left - right; break;
    case INVOKE_MUL: value = left * right; break;
    default: UNREACHABLE();
  }
  if (Smi::is_valid(value)) {
    PUSH(Smi::from(value));
    return sp;
  }
  LargeInteger* result = c->process->object_heap()->allocate_large_integer(value);
  for (int attempts = 1; result == null && attempts < 4; attempts++) {
    sp = interpreter->gc(sp, false, attempts, false, "'allocate integer'", opcode);
    result = c->process->object_heap()->allocate_large_integer(value);
  }
  c->process->object_heap()->leave_primitive();
  if (result == null) {
    interpreter->sp_ = interpreter->push_error(sp, c->program->allocation_failed(), "");
    return null;
  }
  PUSH(result);
  return sp;
}

Object** NativeRuntime::push_double(Object** sp, NativeContext* c, double value) {
  Interpreter* interpreter = c->interpreter;
  Double* result = c->process->object_heap()->allocate_double(value);
  for (int attempts = 1; result == null && attempts < 4; attempts++) {
    sp = interpreter->gc(sp, false, attempts, false, "'allocate float'", 0);
    result = c->process->object_heap()->allocate_double(value);
  }
  c->process->object_heap()->leave_primitive();
  if (result == null) {
    interpreter->sp_ = interpreter->push_error(sp, c->program->allocation_failed(), "");
    return null;
  }
  PUSH(result);
  return sp;
}

extern "C" {

__attribute__((used)) Object** toit_native_int_arithmetic(Object** sp, NativeContext* c, intptr_t opcode) {
  return NativeRuntime::int_arithmetic(sp, c, opcode);
}

__attribute__((used)) Object** toit_native_push_double(Object** sp, NativeContext* c, double value) {
  return NativeRuntime::push_double(sp, c, value);
}

}  // extern "C"

// These save everything that the calls can change, except for the result. See
// the comment in native_abi.h for why.
#define STUB(name, target) STUB_BODY(NATIVE_SYMBOL(name), NATIVE_SYMBOL(target))

#if defined(__aarch64__)
// Functions only preserve the lower halves of q8-q15, so those are saved too.
#define STUB_BODY(name, target)                  \
  __asm__(                                       \
    ".text\n"                                    \
    ".globl " name "\n"                          \
    ".p2align 2\n"                               \
    name ":\n"                                   \
    "stp x29, x30, [sp, #-16]!\n"                \
    "mov x29, sp\n"                              \
    "stp x1, x2, [sp, #-16]!\n"                  \
    "stp x3, x4, [sp, #-16]!\n"                  \
    "stp x5, x6, [sp, #-16]!\n"                  \
    "stp x7, x8, [sp, #-16]!\n"                  \
    "stp x9, x10, [sp, #-16]!\n"                 \
    "stp x11, x12, [sp, #-16]!\n"                \
    "stp x13, x14, [sp, #-16]!\n"                \
    "stp x15, x16, [sp, #-16]!\n"                \
    "stp q0, q1, [sp, #-32]!\n"                  \
    "stp q2, q3, [sp, #-32]!\n"                  \
    "stp q4, q5, [sp, #-32]!\n"                  \
    "stp q6, q7, [sp, #-32]!\n"                  \
    "stp q8, q9, [sp, #-32]!\n"                  \
    "stp q10, q11, [sp, #-32]!\n"                \
    "stp q12, q13, [sp, #-32]!\n"                \
    "stp q14, q15, [sp, #-32]!\n"                \
    "stp q16, q17, [sp, #-32]!\n"                \
    "stp q18, q19, [sp, #-32]!\n"                \
    "stp q20, q21, [sp, #-32]!\n"                \
    "stp q22, q23, [sp, #-32]!\n"                \
    "stp q24, q25, [sp, #-32]!\n"                \
    "stp q26, q27, [sp, #-32]!\n"                \
    "stp q28, q29, [sp, #-32]!\n"                \
    "stp q30, q31, [sp, #-32]!\n"                \
    "bl " target "\n"                            \
    "ldp q30, q31, [sp], #32\n"                  \
    "ldp q28, q29, [sp], #32\n"                  \
    "ldp q26, q27, [sp], #32\n"                  \
    "ldp q24, q25, [sp], #32\n"                  \
    "ldp q22, q23, [sp], #32\n"                  \
    "ldp q20, q21, [sp], #32\n"                  \
    "ldp q18, q19, [sp], #32\n"                  \
    "ldp q16, q17, [sp], #32\n"                  \
    "ldp q14, q15, [sp], #32\n"                  \
    "ldp q12, q13, [sp], #32\n"                  \
    "ldp q10, q11, [sp], #32\n"                  \
    "ldp q8, q9, [sp], #32\n"                    \
    "ldp q6, q7, [sp], #32\n"                    \
    "ldp q4, q5, [sp], #32\n"                    \
    "ldp q2, q3, [sp], #32\n"                    \
    "ldp q0, q1, [sp], #32\n"                    \
    "ldp x15, x16, [sp], #16\n"                  \
    "ldp x13, x14, [sp], #16\n"                  \
    "ldp x11, x12, [sp], #16\n"                  \
    "ldp x9, x10, [sp], #16\n"                   \
    "ldp x7, x8, [sp], #16\n"                    \
    "ldp x5, x6, [sp], #16\n"                    \
    "ldp x3, x4, [sp], #16\n"                    \
    "ldp x1, x2, [sp], #16\n"                    \
    "ldp x29, x30, [sp], #16\n"                  \
    "ret\n")
#elif defined(__riscv) && __riscv_xlen == 64
#if defined(__riscv_flen) && __riscv_flen != 64
#error "The stubs only save floating-point registers with 64 bits"
#endif
#if defined(__riscv_flen)
#define RISCV64_SAVE_FP \
    "fsd ft0, 160(sp)\n" \
    "fsd ft1, 152(sp)\n" \
    "fsd ft2, 144(sp)\n" \
    "fsd ft3, 136(sp)\n" \
    "fsd ft4, 128(sp)\n" \
    "fsd ft5, 120(sp)\n" \
    "fsd ft6, 112(sp)\n" \
    "fsd ft7, 104(sp)\n" \
    "fsd ft8, 96(sp)\n" \
    "fsd ft9, 88(sp)\n" \
    "fsd ft10, 80(sp)\n" \
    "fsd ft11, 72(sp)\n" \
    "fsd fa0, 64(sp)\n" \
    "fsd fa1, 56(sp)\n" \
    "fsd fa2, 48(sp)\n" \
    "fsd fa3, 40(sp)\n" \
    "fsd fa4, 32(sp)\n" \
    "fsd fa5, 24(sp)\n" \
    "fsd fa6, 16(sp)\n" \
    "fsd fa7, 8(sp)\n"
#define RISCV64_LOAD_FP \
    "fld fa7, 8(sp)\n" \
    "fld fa6, 16(sp)\n" \
    "fld fa5, 24(sp)\n" \
    "fld fa4, 32(sp)\n" \
    "fld fa3, 40(sp)\n" \
    "fld fa2, 48(sp)\n" \
    "fld fa1, 56(sp)\n" \
    "fld fa0, 64(sp)\n" \
    "fld ft11, 72(sp)\n" \
    "fld ft10, 80(sp)\n" \
    "fld ft9, 88(sp)\n" \
    "fld ft8, 96(sp)\n" \
    "fld ft7, 104(sp)\n" \
    "fld ft6, 112(sp)\n" \
    "fld ft5, 120(sp)\n" \
    "fld ft4, 128(sp)\n" \
    "fld ft3, 136(sp)\n" \
    "fld ft2, 144(sp)\n" \
    "fld ft1, 152(sp)\n" \
    "fld ft0, 160(sp)\n"
#else
#define RISCV64_SAVE_FP
#define RISCV64_LOAD_FP
#endif
#define STUB_BODY(name, target)                  \
  __asm__(                                       \
    ".text\n"                                    \
    ".globl " name "\n"                          \
    ".p2align 1\n"                               \
    name ":\n"                                   \
    "addi sp, sp, -288\n"                        \
    "sd ra, 280(sp)\n" \
    "sd a1, 272(sp)\n" \
    "sd a2, 264(sp)\n" \
    "sd a3, 256(sp)\n" \
    "sd a4, 248(sp)\n" \
    "sd a5, 240(sp)\n" \
    "sd a6, 232(sp)\n" \
    "sd a7, 224(sp)\n" \
    "sd t0, 216(sp)\n" \
    "sd t1, 208(sp)\n" \
    "sd t2, 200(sp)\n" \
    "sd t3, 192(sp)\n" \
    "sd t4, 184(sp)\n" \
    "sd t5, 176(sp)\n" \
    "sd t6, 168(sp)\n" \
    RISCV64_SAVE_FP                              \
    "call " target "\n"                          \
    RISCV64_LOAD_FP                              \
    "ld t6, 168(sp)\n" \
    "ld t5, 176(sp)\n" \
    "ld t4, 184(sp)\n" \
    "ld t3, 192(sp)\n" \
    "ld t2, 200(sp)\n" \
    "ld t1, 208(sp)\n" \
    "ld t0, 216(sp)\n" \
    "ld a7, 224(sp)\n" \
    "ld a6, 232(sp)\n" \
    "ld a5, 240(sp)\n" \
    "ld a4, 248(sp)\n" \
    "ld a3, 256(sp)\n" \
    "ld a2, 264(sp)\n" \
    "ld a1, 272(sp)\n" \
    "ld ra, 280(sp)\n" \
    "addi sp, sp, 288\n"                         \
    "ret\n")
#elif defined(__riscv)
#if defined(__riscv_flen)
#error "The stubs don't save the floating-point registers of 32-bit RISC-V"
#endif
#define STUB_BODY(name, target)                  \
  __asm__(                                       \
    ".text\n"                                    \
    ".globl " name "\n"                          \
    ".p2align 1\n"                               \
    name ":\n"                                   \
    "addi sp, sp, -64\n"                         \
    "sw ra, 60(sp)\n"                            \
    "sw a1, 56(sp)\n"                            \
    "sw a2, 52(sp)\n"                            \
    "sw a3, 48(sp)\n"                            \
    "sw a4, 44(sp)\n"                            \
    "sw a5, 40(sp)\n"                            \
    "sw a6, 36(sp)\n"                            \
    "sw a7, 32(sp)\n"                            \
    "sw t0, 28(sp)\n"                            \
    "sw t1, 24(sp)\n"                            \
    "sw t2, 20(sp)\n"                            \
    "sw t3, 16(sp)\n"                            \
    "sw t4, 12(sp)\n"                            \
    "sw t5, 8(sp)\n"                             \
    "sw t6, 4(sp)\n"                             \
    "call " target "\n"                          \
    "lw t6, 4(sp)\n"                             \
    "lw t5, 8(sp)\n"                             \
    "lw t4, 12(sp)\n"                            \
    "lw t3, 16(sp)\n"                            \
    "lw t2, 20(sp)\n"                            \
    "lw t1, 24(sp)\n"                            \
    "lw t0, 28(sp)\n"                            \
    "lw a7, 32(sp)\n"                            \
    "lw a6, 36(sp)\n"                            \
    "lw a5, 40(sp)\n"                            \
    "lw a4, 44(sp)\n"                            \
    "lw a3, 48(sp)\n"                            \
    "lw a2, 52(sp)\n"                            \
    "lw a1, 56(sp)\n"                            \
    "lw ra, 60(sp)\n"                            \
    "addi sp, sp, 64\n"                          \
    "ret\n")
#elif defined(__x86_64__)
#define SAVE_XMM(n, offset) "movups %xmm" #n ", " #offset "(%rsp)\n"
#define LOAD_XMM(n, offset) "movups " #offset "(%rsp), %xmm" #n "\n"
#define STUB_BODY(name, target)                  \
  __asm__(                                       \
    ".text\n"                                    \
    ".globl " name "\n"                          \
    ".p2align 4\n"                               \
    name ":\n"                                   \
    "pushq %rbp\n"                               \
    "movq %rsp, %rbp\n"                          \
    "pushq %rcx\n"                               \
    "pushq %rdx\n"                               \
    "pushq %rsi\n"                               \
    "pushq %rdi\n"                               \
    "pushq %r8\n"                                \
    "pushq %r9\n"                                \
    "pushq %r10\n"                               \
    "pushq %r11\n"                               \
    "subq $256, %rsp\n"                          \
    "andq $-16, %rsp\n"                          \
    SAVE_XMM(0, 0) SAVE_XMM(1, 16) SAVE_XMM(2, 32) SAVE_XMM(3, 48)         \
    SAVE_XMM(4, 64) SAVE_XMM(5, 80) SAVE_XMM(6, 96) SAVE_XMM(7, 112)       \
    SAVE_XMM(8, 128) SAVE_XMM(9, 144) SAVE_XMM(10, 160) SAVE_XMM(11, 176)  \
    SAVE_XMM(12, 192) SAVE_XMM(13, 208) SAVE_XMM(14, 224) SAVE_XMM(15, 240) \
    "call " target "\n"                          \
    LOAD_XMM(0, 0) LOAD_XMM(1, 16) LOAD_XMM(2, 32) LOAD_XMM(3, 48)         \
    LOAD_XMM(4, 64) LOAD_XMM(5, 80) LOAD_XMM(6, 96) LOAD_XMM(7, 112)       \
    LOAD_XMM(8, 128) LOAD_XMM(9, 144) LOAD_XMM(10, 160) LOAD_XMM(11, 176)  \
    LOAD_XMM(12, 192) LOAD_XMM(13, 208) LOAD_XMM(14, 224) LOAD_XMM(15, 240) \
    "leaq -64(%rbp), %rsp\n"                     \
    "popq %r11\n"                                \
    "popq %r10\n"                                \
    "popq %r9\n"                                 \
    "popq %r8\n"                                 \
    "popq %rdi\n"                                \
    "popq %rsi\n"                                \
    "popq %rdx\n"                                \
    "popq %rcx\n"                                \
    "popq %rbp\n"                                \
    "ret\n")
#elif defined(__arm__)
// The stubs save the registers that calls can change: r1-r3, r12, the link
// register, and the floating-point registers that aren't saved by the callee.
// r4 keeps the stack aligned to 8 bytes.
#if defined(__ARM_FP) && !defined(__ARM_NEON) && __ARM_ARCH >= 7
// Some of these processors have d16-d31, but the compiler doesn't tell us.
#error "Native code for ARMv7 with floating-point registers needs NEON (like -mfpu=neon)"
#endif
#if defined(__ARM_FP) && defined(__ARM_NEON)
#define ARM_SAVE_FP "vpush {d0-d7}\n" "vpush {d16-d31}\n"
#define ARM_LOAD_FP "vpop {d16-d31}\n" "vpop {d0-d7}\n"
#elif defined(__ARM_FP)
#define ARM_SAVE_FP "vpush {d0-d7}\n"
#define ARM_LOAD_FP "vpop {d0-d7}\n"
#else
#define ARM_SAVE_FP
#define ARM_LOAD_FP
#endif
#define STUB_BODY(name, target)                  \
  __asm__(                                       \
    ".text\n"                                    \
    ".globl " name "\n"                          \
    ".type " name ", %function\n"                \
    ".p2align 2\n"                               \
    name ":\n"                                   \
    "push {r1, r2, r3, r4, r12, lr}\n"           \
    ARM_SAVE_FP                                  \
    "bl " target "\n"                            \
    ARM_LOAD_FP                                  \
    "pop {r1, r2, r3, r4, r12, lr}\n"            \
    "bx lr\n")
#elif defined(__i386__)
#if !defined(__SSE__)
#error "The stubs need SSE to save the floating-point registers of 32-bit x86"
#endif
// The arguments come in eax, edx, ecx and esi (see native_abi.h), and the
// target takes them on the stack. The int target ignores the last one.
#define SAVE_XMM32(n, offset) "movups %xmm" #n ", " #offset "(%esp)\n"
#define LOAD_XMM32(n, offset) "movups " #offset "(%esp), %xmm" #n "\n"
#define STUB_BODY(name, target)                  \
  __asm__(                                       \
    ".text\n"                                    \
    ".globl " name "\n"                          \
    ".p2align 4\n"                               \
    name ":\n"                                   \
    "pushl %ebp\n"                               \
    "movl %esp, %ebp\n"                          \
    "pushl %ecx\n"                               \
    "pushl %edx\n"                               \
    "subl $128, %esp\n"                          \
    "andl $-16, %esp\n"                          \
    SAVE_XMM32(0, 0) SAVE_XMM32(1, 16) SAVE_XMM32(2, 32) SAVE_XMM32(3, 48)  \
    SAVE_XMM32(4, 64) SAVE_XMM32(5, 80) SAVE_XMM32(6, 96) SAVE_XMM32(7, 112) \
    "subl $16, %esp\n"                           \
    "movl %eax, 0(%esp)\n"                       \
    "movl %edx, 4(%esp)\n"                       \
    "movl %ecx, 8(%esp)\n"                       \
    "movl %esi, 12(%esp)\n"                      \
    "call " target "\n"                          \
    "addl $16, %esp\n"                           \
    LOAD_XMM32(0, 0) LOAD_XMM32(1, 16) LOAD_XMM32(2, 32) LOAD_XMM32(3, 48)  \
    LOAD_XMM32(4, 64) LOAD_XMM32(5, 80) LOAD_XMM32(6, 96) LOAD_XMM32(7, 112) \
    "leal -8(%ebp), %esp\n"                      \
    "popl %edx\n"                                \
    "popl %ecx\n"                                \
    "popl %ebp\n"                                \
    "ret\n")
#else
#error "Native code isn't supported on this architecture"
#endif

STUB(toit_native_int_stub, toit_native_int_arithmetic);
STUB(toit_native_double_stub, toit_native_push_double);

void NativeRuntime::illegal(NATIVE_PARAMS) {
  FATAL("illegal native code reached");
}

Object* NativeRuntime::identical(NativeContext* c, Object* a0, Object* a1) {
  Program* program = c->program;
  if (a0 == a1) return c->true_object;
  if (is_double(a0) && is_double(a1)) {
    return program->boolean(Double::cast(a0)->bits() == Double::cast(a1)->bits());
  }
  if (is_large_integer(a0) && is_large_integer(a1)) {
    return program->boolean(LargeInteger::cast(a0)->value() == LargeInteger::cast(a1)->value());
  }
  if (is_string(a0) && is_string(a1)) {
    return program->boolean(String::cast(a0)->compare(String::cast(a1)) == 0);
  }
  return c->false_object;
}

bool NativeRuntime::is_interface(NativeContext* c, Object* value, word offset) {
  return dispatch_index(c, value, offset) >= 0;
}

}  // namespace toit
