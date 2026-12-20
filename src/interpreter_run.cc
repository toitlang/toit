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

#include <math.h>

#include "flags.h"
#include "hw_perf.h"
#include "primitive_policy.h"
#include "printing.h"
#include "process.h"
#include "process_group.h"
#include "scheduler.h"
#include "vm.h"

#include "objects_inline.h"

#if defined(TOIT_EMBEDDED)
#undef TOIT_CHECK_PROPAGATED_TYPES
#endif

#if defined(TOIT_CHECK_PROPAGATED_TYPES)
#include "compiler/propagation/type_database.h"
#endif

namespace toit {

inline bool Interpreter::are_smis(Object* a, Object* b) {
  uword bits = reinterpret_cast<uword>(a) | reinterpret_cast<uword>(b);
  bool result = is_smi(reinterpret_cast<Object*>(bits));
  // The or-trick only works if smis are tagged with a zero-bit.
  // The following ASSERT makes sure we catch any change to this scheme.
  ASSERT(!result || (is_smi(a) && is_smi(b)));
  return result;
}

inline bool Interpreter::are_floats(Object* a, Object* b) {
  uword bits = reinterpret_cast<uword>(a) & reinterpret_cast<uword>(b);
  bool has_smi = is_smi(reinterpret_cast<Object*>(bits));
  if (has_smi) return false;
  return HeapObject::cast(a)->has_class_tag(DOUBLE_TAG) &&
         HeapObject::cast(b)->has_class_tag(DOUBLE_TAG);
}

inline bool Interpreter::is_true_value(Program* program, Object* value) const {
  // Only false and null are considered false values.
  if (value == program->false_object()) return false;
  if (value == program->null_object()) return false;
  return true;
}

inline bool Interpreter::typecheck_class(Program* program,
                                         Object* value,
                                         int class_index,
                                         bool is_nullable) const {
  if (is_nullable && value == program->null_object()) {
    return true;
  } else {
    Smi* class_id = is_smi(value)
        ? program->smi_class_id()
        : HeapObject::cast(value)->class_id();
    int value_class_id = Smi::value(class_id);
    int start_id = program->class_check_ids[2 * class_index];
    int end_id = program->class_check_ids[2 * class_index + 1];
    return start_id <= value_class_id && value_class_id < end_id;
  }
}

inline bool Interpreter::typecheck_interface(Program* program,
                                             Object* value,
                                             int interface_selector_index,
                                             bool is_nullable) const {
  if (is_nullable && value == program->null_object()) return true;
  word selector_offset = program->interface_check_offsets[interface_selector_index];
  Method target = program->find_method(value, selector_offset);
  return target.is_valid();
}

Method Program::find_method(Object* receiver, word offset) {
  Smi* class_id = is_smi(receiver) ? smi_class_id() : HeapObject::cast(receiver)->class_id();
  int index = Smi::value(class_id) + offset;
  int entry_id = dispatch_table[index];
  if (entry_id == -1) return Method::invalid();
  Method entry(bytecodes, entry_id);
  if (entry.selector_offset() != offset) return Method::invalid();
  return entry;
}

// OPCODE_TRACE is only called from within Interpreter::run which gives access to:
//   uint8* bcp;
#define OPCODE_TRACE() \
  if (Flags::trace) trace(bcp);

// Dispatching helper macros.
#define DISPATCH(n)                                                                \
    { ASSERT(program->bytecodes.data() <= bcp + n);                                \
      ASSERT(bcp + n < program->bytecodes.data() + program->bytecodes.length());   \
      ASSERT(!process_->object_heap()->has_pending_limit());                       \
      bcp += n;                                                                    \
      Opcode next = static_cast<Opcode>(*bcp);                                     \
      OPCODE_TRACE()                                                               \
      goto *dispatch_table[next];                                                  \
    }
#define DISPATCH_TO(opcode)                                 \
    goto interpret_##opcode

// Opcode definition macros.
#define OPCODE_BEGIN(opcode)                                \
  interpret_##opcode: {                                     \
    static const int _length_ = opcode##_LENGTH

#define OPCODE_END()                                        \
    DISPATCH(_length_);                                     \
  }

// Definition of byte code with wide variant.
#define OPCODE_BEGIN_WITH_WIDE(opcode, arg) {               \
  uword arg;                                                \
  int _length_;                                             \
  interpret_##opcode##_WIDE:                                \
    _length_ = opcode##_WIDE_LENGTH;                        \
    arg = Utils::read_unaligned_uint16(bcp + 1);            \
    goto interpret_##opcode##_impl;                         \
  interpret_##opcode:                                       \
    _length_ = opcode##_LENGTH;                             \
    arg = bcp[1];                                           \
  interpret_##opcode##_impl:

#define PUSH(o)            ({ Object* _o_ = o; *(--sp) = _o_; })
#define POP()              (*(sp++))
#define DROP1()            (sp++)
#define DROP(n)            ({ int _n_ = n; sp += _n_; })
#define STACK_AT(n)        ({ int _n_ = n; (*(sp + _n_)); })
#define STACK_AT_PUT(n, o) ({ int _n_ = n; Object* _o_ = o; *(sp + _n_) = _o_; })

#define STACK_MOVE(to, from, amount) \
    ({ int _to_ = to; int _from_ = from; int _amount_ = amount; \
       memmove(sp + _to_ - _amount_, sp + _from_ - _amount_, amount * sizeof(Object*)); })

#define B_ARG1(name) uint8 name = bcp[1];
#define S_ARG1(name) uint16 name = Utils::read_unaligned_uint16(bcp + 1);

// CHECK_STACK_OVERFLOW checks if there is enough stack space to call
// the given target method.
#define CHECK_STACK_OVERFLOW(target)                                  \
  if (sp - target.max_height() < watermark_) {                        \
    HANDLE_STACK_OVERFLOW(target)                                     \
  }

// The slow path of CHECK_STACK_OVERFLOW.
#define HANDLE_STACK_OVERFLOW(target)                                 \
  { OverflowState state;                                              \
    sp = handle_stack_overflow(sp, &state, target);                   \
    switch (state) {                                                  \
      case OVERFLOW_RESUME:                                           \
        break;                                                        \
      case OVERFLOW_PREEMPT:                                          \
        preemption_method_header_bcp_ = target.header_bcp();          \
        static_assert(FRAME_SIZE == 2, "Unexpected frame size");      \
        PUSH(reinterpret_cast<Object*>(target.entry()));              \
        PUSH(program->frame_marker());                                \
        store_stack(sp, target);                                      \
        if (Flags::trace) printf("[preempted from interpretation]\n"); \
        return Result(Result::PREEMPTED);                             \
      case OVERFLOW_EXCEPTION:                                        \
        goto THROW_IMPLEMENTATION;                                    \
    }                                                                 \
  }

// CHECK_PREEMPT checks for preemption by looking at the watermark. The
// preemption itself is shared by all sites (PREEMPT_AT_BRANCH), which keeps
// Interpreter::run small (it is in IRAM on the ESP32).
#define CHECK_PREEMPT(entry)                                          \
  if (__builtin_expect(watermark_ == PREEMPTION_MARKER, 0)) {         \
    preemption_entry = entry;                                         \
    goto PREEMPT_AT_BRANCH;                                           \
  }

#ifdef TOIT_CHECK_PROPAGATED_TYPES
#define CHECK_PROPAGATED_TYPES_METHOD_ENTRY(target)   \
  if (propagated_types) {                             \
    propagated_types->check_method_entry(target, sp); \
  }
#define CHECK_PROPAGATED_TYPES_TOP()                  \
  if (propagated_types) {                             \
    propagated_types->check_top(bcp, *sp);            \
  }
#define CHECK_PROPAGATED_TYPES_RETURN()               \
  if (propagated_types) {                             \
    propagated_types->check_return(bcp, *sp);         \
  }
#define CHECK_PROPAGATED_TYPES_PRIMITIVE(module, index, arguments, value, is_failure) \
  if (propagated_types) {                                                               \
    propagated_types->check_primitive(module, index, arguments, value, is_failure);     \
  }
#else
#define CHECK_PROPAGATED_TYPES_METHOD_ENTRY(target)
#define CHECK_PROPAGATED_TYPES_TOP()
#define CHECK_PROPAGATED_TYPES_RETURN()
#define CHECK_PROPAGATED_TYPES_PRIMITIVE(module, index, arguments, value, is_failure)
#endif

// The stack overflow handling of calls is shared by all call sites
// (CALL_STACK_OVERFLOW), which keeps Interpreter::run small (it is in IRAM
// on the ESP32).
#define CALL_METHOD_WITH_RETURN_ADDRESS(target, return_address)       \
  static_assert(FRAME_SIZE == 2, "Unexpected frame size");            \
  PUSH(reinterpret_cast<Object*>(return_address));                    \
  PUSH(program->frame_marker());                                      \
  if (__builtin_expect(sp - target.max_height() < watermark_, 0)) {   \
    call_target = target;                                             \
    goto CALL_STACK_OVERFLOW;                                         \
  }                                                                   \
  CHECK_PROPAGATED_TYPES_METHOD_ENTRY(target);                        \
  bcp = target.entry();                                               \
  DISPATCH(0)

#define CALL_METHOD(target, offset)                                   \
  CALL_METHOD_WITH_RETURN_ADDRESS(target, bcp + offset)

// Whether the given object is part of the (read-only) program heap.
#define ON_PROGRAM_HEAP(object) \
  (reinterpret_cast<uword>(object) - program_heap_start < program_heap_size)

// Run-time check of field accesses. The receiver must be an instance (or a
// task) and the field index must be inside the instance. The structural
// verifier does not prove the receivers of field accesses, so the field
// accesses of every process whose policy is untrusted are checked (of every
// process in builds with TOIT_CHECKED_FIELD_ACCESS): a malformed access
// becomes a Toit exception (via program_failure) instead of a read or write
// past the end of an object.
//
// Such processes run with a dispatch table that sends the field bytecodes
// and the field accessor calls to entries that check the access first (see
// Interpreter::run), so the other processes don't pay for the check.
//
// Kept minimal: a tag test on the pointer, one header load, one class-bits
// load, two compares. The header holds the class tag in its low bits and the
// class id above them; the class bits hold the instance size in words.
static inline bool field_access_ok(const uint16* class_bits, Object* object, word index) {
  if (!is_heap_object(object)) return false;
  word header = Smi::value(HeapObject::cast(object)->header());
  word tag = header & HeapObject::CLASS_TAG_MASK;
  if (tag != INSTANCE_TAG && tag != TASK_TAG) return false;
  word size_in_words = (class_bits[header >> HeapObject::CLASS_ID_OFFSET] >> HeapObject::CLASS_ID_OFFSET) & Program::INSTANCE_SIZE_MASK;
  return static_cast<uword>(index) + (HeapObject::SIZE / WORD_SIZE) < static_cast<uword>(size_in_words);
}

// The checks of the checked dispatch table's entries and the failure paths
// of the run-time checks are out of line (not inlined into
// Interpreter::run): on the ESP32 the interpreter runs from IRAM, which is
// small, and only untrusted processes and malformed programs execute them.
// These functions are not IRAM_ATTR, so they are in flash. (Not 'cold':
// GCC then lays out Interpreter::run less well on x86-64, about 0.5
// percent more instructions on pystone.)
#define INTERPRETER_OUT_OF_LINE __attribute__((noinline))

// Whether the field access of the field bytecode at bcp is legal (see
// field_access_ok).
static INTERPRETER_OUT_OF_LINE bool checked_field_access_ok(Program* program, Object** sp, const uint8* bcp) {
  Object* object;
  word index;
  switch (*bcp) {
    case LOAD_FIELD:
      object = sp[0];
      index = bcp[1];
      break;
    case LOAD_FIELD_WIDE:
      object = sp[0];
      index = Utils::read_unaligned_uint16(bcp + 1);
      break;
    case LOAD_FIELD_LOCAL:
      object = sp[bcp[1] & 0x0f];
      index = bcp[1] >> 4;
      break;
    case POP_LOAD_FIELD_LOCAL:
      object = sp[(bcp[1] & 0x0f) + 1];
      index = bcp[1] >> 4;
      break;
    case STORE_FIELD:
    case STORE_FIELD_POP:
      object = sp[1];
      index = bcp[1];
      break;
    case STORE_FIELD_WIDE:
      object = sp[1];
      index = Utils::read_unaligned_uint16(bcp + 1);
      break;
    default:
      return false;
  }
  return field_access_ok(program->class_bits.data(), object, index);
}

// The field accessor that a virtual getter or setter call (or INVOKE_SIZE)
// of a checked process must call instead of inlining it, or an invalid
// method if the target is not a field accessor.
static INTERPRETER_OUT_OF_LINE Method checked_field_accessor(Program* program, Object* receiver, const uint8* bcp) {
  Method target = program->find_method(receiver, Utils::read_unaligned_uint16(bcp + 1));
  if (!target.is_valid() || !target.is_field_accessor()) return Method::invalid();
  return target;
}

static INTERPRETER_OUT_OF_LINE void print_corrupt_stack(Program* program, uint8* bcp) {
  fprintf(stderr, "Corrupt stack at bci %d: terminating the process\n",
          program->absolute_bci_from_bcp(bcp));
}

// The entry of the checked dispatch table for the given opcode.
#define CHECKED_DISPATCH_TARGET(opcode)                                       \
  (opcode == LOAD_FIELD             ? &&checked_LOAD_FIELD             :      \
   opcode == LOAD_FIELD_WIDE        ? &&checked_LOAD_FIELD_WIDE        :      \
   opcode == LOAD_FIELD_LOCAL       ? &&checked_LOAD_FIELD_LOCAL       :      \
   opcode == POP_LOAD_FIELD_LOCAL   ? &&checked_POP_LOAD_FIELD_LOCAL   :      \
   opcode == STORE_FIELD            ? &&checked_STORE_FIELD            :      \
   opcode == STORE_FIELD_WIDE       ? &&checked_STORE_FIELD_WIDE       :      \
   opcode == STORE_FIELD_POP        ? &&checked_STORE_FIELD_POP        :      \
   opcode == INVOKE_VIRTUAL_GET     ? &&checked_INVOKE_VIRTUAL_GET     :      \
   opcode == INVOKE_VIRTUAL_SET     ? &&checked_INVOKE_VIRTUAL_SET     :      \
   &&interpret_##opcode)

inline word bit_or(word a, word b) { return a | b; }
inline word bit_xor(word a, word b) { return a ^ b; }
inline word bit_and(word a, word b) { return a & b; }
inline word add(word a, word b) { return a + b; }
inline word sub(word a, word b) { return a - b; }
inline word mul(word a, word b) { return a * b; }

// Returns false if not smis or overflow.
inline bool intrinsic_add(Object* a, Object* b, Smi** result) {
  return Interpreter::are_smis(a, b) &&
#ifdef BUILD_32
    !__builtin_add_overflow((word) a, (word) b, (word*) result);
#elif BUILD_64
    !LP64(__builtin_sadd,_overflow)((word) a, (word) b, (word*) result);
#endif
}

// Returns false if not smis or overflow.
inline bool intrinsic_sub(Object* a, Object* b, Smi** result) {
  return Interpreter::are_smis(a, b) &&
#ifdef BUILD_32
    !__builtin_sub_overflow((word) a, (word) b, (word*) result);
#elif BUILD_64
    !LP64(__builtin_ssub,_overflow)((word) a, (word) b, (word*) result);
#endif
}

// Returns false if not smis or overflow.
inline bool intrinsic_mul(Object* a, Object* b, Smi** result) {
  return Interpreter::are_smis(a, b) &&
#ifdef BUILD_32
    !__builtin_mul_overflow((word) a, ((word) b) >> 1, (word*) result);
#elif BUILD_64
    !LP64(__builtin_smul,_overflow)((word) a, ((word) b) >> 1, (word*) result);
#endif
}

inline bool intrinsic_shl(Object* a, Object* b, Smi** result) {
  if (!Interpreter::are_smis(a, b)) return false;
  word bits_to_shift = Smi::value(b);
  if (bits_to_shift < 0 || bits_to_shift >= WORD_BIT_SIZE) return false;
  // Shift unsigned: shifting a negative value, or into the sign bit, is
  // undefined behavior for signed integers.
  *result = (Smi*) (((uword) a) << bits_to_shift);
  // Only succeed if no bits are lost.
  return ((word) a) == (((word) *result) >> bits_to_shift);
}

inline bool intrinsic_shr(Object* a, Object* b, Smi** result) {
  if (!Interpreter::are_smis(a, b)) return false;
  word bits_to_shift = Smi::value(b);
  if (bits_to_shift < 0 || bits_to_shift >= WORD_BIT_SIZE) return false;
  *result = Smi::from(Smi::value(a) >> bits_to_shift);
  return true;
}

inline bool intrinsic_ushr(Object* a, Object* b, Smi** result) {
  if (!Interpreter::are_smis(a, b)) return false;
  word bits_to_shift = Smi::value(b);
  word a_value = Smi::value(a);
  if (bits_to_shift < 0 || bits_to_shift >= WORD_BIT_SIZE || a_value < 0) return false;
  *result = Smi::from(a_value >> bits_to_shift);
  return true;
}

Interpreter::Result Interpreter::run() {
#define LABEL(opcode, length, format, print) &&interpret_##opcode,
  // On EC618 (no data cache), place the dispatch table in RAM for fast access.
#ifdef TOIT_EC618
  static void* unchecked_dispatch_table[] __attribute__((section(".data"))) = {
#elif defined(__clang__) && defined(TOIT_FREERTOS)
  // GCC keeps this never-written table in .data (internal RAM); clang makes
  // it a constant and puts it into flash (rodata), behind the flash cache.
  // ESP-IDF places .dram1.* in internal RAM.
  static void* unchecked_dispatch_table[] __attribute__((section(".dram1.toit_dispatch"))) = {
#else
  static void* unchecked_dispatch_table[] = {
#endif
    BYTECODES(LABEL)
  };
#undef LABEL
  // The dispatch table of processes whose field accesses are checked (see
  // field_access_ok).
#define LABEL(opcode, length, format, print) CHECKED_DISPATCH_TARGET(opcode),
  static void* const checked_dispatch_table[] = {
    BYTECODES(LABEL)
  };
#undef LABEL

  if (process_->program()->is_format2()) return run_v2();

  // We sometimes suspend processes and collect their garbage
  // from the outside. In that case, we are not calling the GC
  // after a failed allocation attempt, so we do not get the
  // pending heap limit installed. Do it here before starting
  // the interpretation.
  process_->object_heap()->leave_primitive();

  // Interpretation state.
  Program* program = process_->program();
  method_entries_ = process_->group()->method_entries();
  const uword program_heap_start = reinterpret_cast<uword>(program);
  const uword program_heap_size = program->size_no_assets();
  // The target of a call that takes a shared slow path (CALL_STACK_OVERFLOW,
  // CALL_FIELD_ACCESSOR).
  Method call_target = Method::invalid();
  // The method entry of a branch that is preempted (PREEMPT_AT_BRANCH).
  uint8* preemption_entry = null;
  // The policy of a process never changes.
  bool check_field_accesses = process_->policy()->is_untrusted();
#ifdef TOIT_CHECKED_FIELD_ACCESS
  check_field_accesses = true;
#endif
  void* const* dispatch_table = check_field_accesses ? checked_dispatch_table : unchecked_dispatch_table;
#ifdef TOIT_CHECK_PROPAGATED_TYPES
  compiler::TypeDatabase* propagated_types = compiler::TypeDatabase::compute(program);
#endif
  preemption_method_header_bcp_ = null;
  uword index__ = 0;
  Object** sp;
  uint8* bcp;

  { Method pending = Method::invalid();
    sp = load_stack(&pending);
    static_assert(FRAME_SIZE == 2, "Unexpected frame size");
    Object* frame_marker = POP();
    ASSERT(frame_marker == program->frame_marker());
    bcp = reinterpret_cast<uint8*>(POP());
    // When we are preempted at a call-site, we haven't done the
    // correct stack overflow check yet. We do the check now,
    // using the remembered 'pending' target method.
    // This is also another preemption check so we risk making no
    // progress if we keep getting preempted.
    if (pending.is_valid()) CHECK_STACK_OVERFLOW(pending);
  }

  // Dispatch to the first bytecode. Here we go!
  DISPATCH(0);

  OPCODE_BEGIN_WITH_WIDE(LOAD_LOCAL, stack_offset);
    PUSH(STACK_AT(stack_offset));
  OPCODE_END();

  OPCODE_BEGIN(LOAD_LOCAL_0);
    PUSH(STACK_AT(0));
  OPCODE_END();

  OPCODE_BEGIN(LOAD_LOCAL_1);
    PUSH(STACK_AT(1));
  OPCODE_END();

  OPCODE_BEGIN(LOAD_LOCAL_2);
    PUSH(STACK_AT(2));
  OPCODE_END();

  OPCODE_BEGIN(LOAD_LOCAL_3);
    PUSH(STACK_AT(3));
  OPCODE_END();

  OPCODE_BEGIN(LOAD_LOCAL_4);
    PUSH(STACK_AT(4));
  OPCODE_END();

  OPCODE_BEGIN(LOAD_LOCAL_5);
    PUSH(STACK_AT(5));
  OPCODE_END();

  OPCODE_BEGIN(POP_LOAD_LOCAL);
    B_ARG1(stack_offset);
    STACK_AT_PUT(0, STACK_AT(stack_offset + 1));
  OPCODE_END();

  OPCODE_BEGIN(STORE_LOCAL);
    B_ARG1(stack_offset);
    Object* value = STACK_AT(0);
    STACK_AT_PUT(stack_offset, value);
  OPCODE_END();

  OPCODE_BEGIN(STORE_LOCAL_POP);
    B_ARG1(stack_offset);
    Object* value = POP();
    STACK_AT_PUT(stack_offset - 1, value);
  OPCODE_END();

  OPCODE_BEGIN(LOAD_OUTER);
    B_ARG1(stack_offset);
    Object* block = POP();
    Object** block_ptr = checked_from_block(block, sp, stack_offset);
    if (block_ptr == null) goto PROGRAM_FAILURE;
    PUSH(block_ptr[stack_offset]);
    CHECK_PROPAGATED_TYPES_TOP();
  OPCODE_END();

  OPCODE_BEGIN(STORE_OUTER);
    B_ARG1(stack_offset);
    Object* value = POP();
    Object* block = POP();
    Object** block_ptr = checked_from_block(block, sp, stack_offset);
    if (block_ptr == null) goto PROGRAM_FAILURE;
    block_ptr[stack_offset] = value;
    PUSH(value);
  OPCODE_END();

  // The entry of the checked dispatch table for the field bytecodes checks
  // the access and continues with the bytecode.
  // (One entry per bytecode, each a call and two jumps, rather than one
  // shared entry that continues through the unchecked table: that would be
  // a second computed goto in this function.)
#define CHECKED_FIELD_ACCESS(opcode)                                       \
  checked_##opcode:                                                        \
    if (!checked_field_access_ok(program, sp, bcp)) goto PROGRAM_FAILURE;  \
    goto interpret_##opcode;
  CHECKED_FIELD_ACCESS(LOAD_FIELD)
  CHECKED_FIELD_ACCESS(LOAD_FIELD_WIDE)
  CHECKED_FIELD_ACCESS(LOAD_FIELD_LOCAL)
  CHECKED_FIELD_ACCESS(POP_LOAD_FIELD_LOCAL)
  CHECKED_FIELD_ACCESS(STORE_FIELD)
  CHECKED_FIELD_ACCESS(STORE_FIELD_WIDE)
  CHECKED_FIELD_ACCESS(STORE_FIELD_POP)
#undef CHECKED_FIELD_ACCESS

  OPCODE_BEGIN_WITH_WIDE(LOAD_FIELD, field_index);
    Object* object = POP();
    Instance* instance = Instance::cast(object);
    PUSH(instance->at(field_index));
    CHECK_PROPAGATED_TYPES_TOP();
  OPCODE_END();

  OPCODE_BEGIN(LOAD_FIELD_LOCAL);
    B_ARG1(encoded);
    int local = encoded & 0x0f;
    int field = encoded >> 4;
    Object* object = STACK_AT(local);
    Instance* instance = Instance::cast(object);
    PUSH(instance->at(field));
    CHECK_PROPAGATED_TYPES_TOP();
  OPCODE_END();

  OPCODE_BEGIN(POP_LOAD_FIELD_LOCAL);
    B_ARG1(encoded);
    int local = encoded & 0x0f;
    int field = encoded >> 4;
    Object* object = STACK_AT(local + 1);
    Instance* instance = Instance::cast(object);
    STACK_AT_PUT(0, instance->at(field));
    CHECK_PROPAGATED_TYPES_TOP();
  OPCODE_END();

  OPCODE_BEGIN_WITH_WIDE(STORE_FIELD, field_index);
    Object* value = STACK_AT(0);
    Object* object = STACK_AT(1);
    // The program heap is shared and read-only.
    if (ON_PROGRAM_HEAP(object)) goto PROGRAM_FAILURE;
    DROP(2);
    Instance* instance = Instance::cast(object);
    instance->at_put(field_index, value);
    PUSH(value);
  OPCODE_END();

  OPCODE_BEGIN(STORE_FIELD_POP);
    B_ARG1(field_index)
    Object* value = STACK_AT(0);
    Object* object = STACK_AT(1);
    // The program heap is shared and read-only.
    if (ON_PROGRAM_HEAP(object)) goto PROGRAM_FAILURE;
    DROP(2);
    Instance* instance = Instance::cast(object);
    instance->at_put(field_index, value);
  OPCODE_END();

  OPCODE_BEGIN_WITH_WIDE(LOAD_LITERAL, literal_index);
    PUSH(program->literals.at(literal_index));
  OPCODE_END();

  OPCODE_BEGIN(LOAD_NULL);
    PUSH(program->null_object());
  OPCODE_END();

  OPCODE_BEGIN(LOAD_SMI_0);
    PUSH(Smi::from(0));
  OPCODE_END();

  OPCODE_BEGIN(LOAD_SMIS_0);
    int number_of_zeros = bcp[1];
    for (int i = 0; i < number_of_zeros; i++) {
      PUSH(Smi::from(0));
    }
  OPCODE_END();

  OPCODE_BEGIN(LOAD_SMI_1);
    PUSH(Smi::from(1));
  OPCODE_END();

  OPCODE_BEGIN(LOAD_SMI_U8);
    PUSH(Smi::from(bcp[1]));
  OPCODE_END();

  OPCODE_BEGIN(LOAD_SMI_U16);
    PUSH(Smi::from(Utils::read_unaligned_uint16(bcp + 1)));
  OPCODE_END();

  OPCODE_BEGIN(LOAD_SMI_U32);
    PUSH(Smi::from(Utils::read_unaligned_uint32(bcp + 1)));
  OPCODE_END();

  OPCODE_BEGIN(LOAD_METHOD);
    PUSH(Smi::from(Utils::read_unaligned_uint32(bcp + 1)));
  OPCODE_END();

  OPCODE_BEGIN_WITH_WIDE(LOAD_GLOBAL_VAR, global_index);
    Object** global_variables = process_->object_heap()->global_variables();
    PUSH(global_variables[global_index]);
    CHECK_PROPAGATED_TYPES_TOP();
  OPCODE_END();

  OPCODE_BEGIN(LOAD_GLOBAL_VAR_DYNAMIC);
    int global_index = Smi::value(POP());
    if (!(0 <= global_index && global_index < program->global_variables.length())) {
      PUSH(Smi::from(program->absolute_bci_from_bcp(bcp)));
      Method target = program->program_failure();
      CALL_METHOD(target, LOAD_GLOBAL_VAR_DYNAMIC_LENGTH);
    }
    Object** global_variables = process_->object_heap()->global_variables();
    PUSH(global_variables[global_index]);
  OPCODE_END();

  OPCODE_BEGIN_WITH_WIDE(LOAD_GLOBAL_VAR_LAZY, global_index);
    Object** global_variables = process_->object_heap()->global_variables();
    Object* value = global_variables[global_index];
    if (is_instance(value)) {
      Instance* instance = Instance::cast(value);
      if (instance->class_id() == program->lazy_initializer_class_id()) {
        PUSH(Smi::from(global_index));
        PUSH(instance);
        Method target = program->run_global_initializer();
        CALL_METHOD(target, _length_);
      } else {
        PUSH(value);
      }
    } else {
      PUSH(value);
    }
    CHECK_PROPAGATED_TYPES_TOP();
  OPCODE_END();

  OPCODE_BEGIN_WITH_WIDE(STORE_GLOBAL_VAR, global_index);
    Object** global_variables = process_->object_heap()->global_variables();
    global_variables[global_index] = STACK_AT(0);
  OPCODE_END();

  OPCODE_BEGIN(STORE_GLOBAL_VAR_DYNAMIC);
    Object* value = POP();
    int global_index = Smi::value(POP());
    if (!(0 <= global_index && global_index < program->global_variables.length())) {
      PUSH(Smi::from(program->absolute_bci_from_bcp(bcp)));
      Method target = program->program_failure();
      CALL_METHOD(target, STORE_GLOBAL_VAR_DYNAMIC_LENGTH);
    }
    Object** global_variables = process_->object_heap()->global_variables();
    global_variables[global_index] = value;
  OPCODE_END();

  OPCODE_BEGIN(LOAD_BLOCK);
    B_ARG1(index);
    PUSH(to_block(sp + index));
  OPCODE_END();

  OPCODE_BEGIN(LOAD_OUTER_BLOCK);
    B_ARG1(index);
    Object* block = POP();
    Object** block_ptr = checked_from_block(block, sp, index);
    if (block_ptr == null) goto PROGRAM_FAILURE;
    PUSH(to_block(&block_ptr[index]));
  OPCODE_END();

  OPCODE_BEGIN(POP);
    B_ARG1(index);
    if (Flags::preempt_a_lot) preempt();
    ASSERT(index > 0);
    DROP(index);
  OPCODE_END();

  OPCODE_BEGIN(POP_1);
    if (Flags::preempt_a_lot) preempt();
    DROP1();
  OPCODE_END();

  OPCODE_BEGIN_WITH_WIDE(ALLOCATE, class_index);
    process_->set_current_bcp(bcp);
    Object* result = process_->object_heap()->allocate_instance(Smi::from(class_index));
    for (int attempts = 1; result == null && attempts < 4; attempts++) {
#ifdef TOIT_GC_LOGGING
      if (attempts == 3) {
        printf("[gc @ %p%s | 3rd time allocate failure %zd]\n",
            process_, VM::current()->scheduler()->is_boot_process(process_) ? "*" : " ",
            class_index);
      }
#endif //TOIT_GC_LOGGING
      sp = gc(sp, false, attempts, false, "'allocate instance'", class_index);
      result = process_->object_heap()->allocate_instance(Smi::from(class_index));
    }
    process_->object_heap()->leave_primitive();
    process_->set_current_bcp(null);

    if (result == null) {
      sp = push_error(sp, program->allocation_failed(), "");
      goto THROW_IMPLEMENTATION;
    }
    PUSH(result);
    if (Flags::gc_a_lot) {
      sp = gc(sp, false, 1, false, "'gc a lot'");
      process_->object_heap()->leave_primitive();
    }
  OPCODE_END();

  OPCODE_BEGIN_WITH_WIDE(IS_CLASS, encoded);
    int class_index = encoded >> 1;
    bool is_nullable = (encoded & 1) != 0;
    Object* value = STACK_AT(0);
    bool succeeded = typecheck_class(program, value, class_index, is_nullable);
    STACK_AT_PUT(0, succeeded ? program->true_object() : program->false_object());
  OPCODE_END();

  OPCODE_BEGIN_WITH_WIDE(IS_INTERFACE, encoded);
    int interface_selector_index = encoded >> 1;
    bool is_nullable = (encoded & 1) != 0;
    Object* value = STACK_AT(0);
    bool succeeded = typecheck_interface(program, value, interface_selector_index, is_nullable);
    STACK_AT_PUT(0, succeeded ? program->true_object() : program->false_object());
  OPCODE_END();

  OPCODE_BEGIN_WITH_WIDE(AS_CLASS, encoded);
    int class_index = encoded >> 1;
    bool is_nullable = (encoded & 1) != 0;
    Object* value = STACK_AT(0);
    bool succeeded = typecheck_class(program, value, class_index, is_nullable);
    if (succeeded) {
      // Do nothing. Keep the object.
    } else {
      // The receiver is still on the stack.
      // Push the absolute bci of the as-check, so that we can find the class name.
      PUSH(Smi::from(program->absolute_bci_from_bcp(bcp + _length_)));
      Method target = program->as_check_failure();
      CALL_METHOD(target, _length_);
    }
  OPCODE_END();

  OPCODE_BEGIN_WITH_WIDE(AS_INTERFACE, encoded);
    int interface_selector_index = encoded >> 1;
    bool is_nullable = (encoded & 1) != 0;
    Object* value = STACK_AT(0);
    bool succeeded = typecheck_interface(program, value, interface_selector_index, is_nullable);
    if (succeeded) {
      // Do nothing. Keep the object.
    } else {
      // The receiver is still on the stack.
      // Push the absolute bci of the as-check, so that we can find the interface name.
      PUSH(Smi::from(program->absolute_bci_from_bcp(bcp + _length_)));
      Method target = program->as_check_failure();
      CALL_METHOD(target, _length_);
    }
  OPCODE_END();

  OPCODE_BEGIN(AS_LOCAL);
    B_ARG1(encoded);
    int local = encoded >> 5;
    bool is_nullable = false;
    int class_interface_index = encoded & 0x1F;
    Object* value = STACK_AT(local);
    bool succeeded = typecheck_class(program, value, class_interface_index, is_nullable);
    if (succeeded) {
      // Do nothing.
    } else {
      PUSH(value);
      // Push the absolute bci of the as-check, so that we can find the interface name.
      PUSH(Smi::from(program->absolute_bci_from_bcp(bcp + AS_LOCAL_LENGTH)));
      Method target = program->as_check_failure();
      CALL_METHOD(target, AS_LOCAL_LENGTH);
    }
  OPCODE_END();

  OPCODE_BEGIN(INVOKE_STATIC);
    S_ARG1(offset);
    Method target(program->bytecodes, program->dispatch_table[offset]);
    CALL_METHOD(target, INVOKE_STATIC_LENGTH);
  OPCODE_END();

  OPCODE_BEGIN(INVOKE_STATIC_TAIL);
    S_ARG1(offset);
    unsigned height = bcp[3];
    unsigned outer_arity = bcp[4];
    Method target(program->bytecodes, program->dispatch_table[offset]);
    unsigned call_arity = target.arity();
    // Find bcp.
    static_assert(FRAME_SIZE == 2, "Unexpected frame size");
    ASSERT(STACK_AT(height) == program->frame_marker());
    uint8* return_address = reinterpret_cast<uint8*>(STACK_AT(height + 1));

    int parameter_start = height + FRAME_SIZE + outer_arity;
    // Move the arguments, overwriting the parameters to the function.
    STACK_MOVE(parameter_start, call_arity, call_arity);
    DROP(height + FRAME_SIZE + outer_arity - call_arity);
    CALL_METHOD_WITH_RETURN_ADDRESS(target, return_address);
  OPCODE_END();

  OPCODE_BEGIN(INVOKE_BLOCK);
    B_ARG1(index);
    Method target = checked_block_method(program, STACK_AT(index - 1), sp);
    if (!target.is_valid()) goto PROGRAM_FAILURE;
    int extra = index - target.arity();
    if (extra < 0) {
      PUSH(program->true_object());  // It's a block.
      PUSH(Smi::from(target.arity()));
      PUSH(Smi::from(index));
      PUSH(Smi::from(program->absolute_bci_from_bcp(target.entry())));
      target = program->code_failure();
    } else {
      DROP(extra);
    }
    CALL_METHOD(target, INVOKE_BLOCK_LENGTH);
  OPCODE_END();

  OPCODE_BEGIN(INVOKE_INITIALIZER_TAIL);
    unsigned height = bcp[1];
    unsigned outer_arity = bcp[2];
    Object* method_id = POP();
    height--;
    // The method id comes from a 'LazyInitializer_' object, which the
    // program can modify.
    Method target = checked_method(program, method_id);
    unsigned call_arity = target.is_valid() ? target.arity() : 0;
    if (!target.is_valid() || !target.is_normal_method() || call_arity != 0) {
      PUSH(Smi::from(program->absolute_bci_from_bcp(bcp)));
      target = program->program_failure();
      CALL_METHOD(target, INVOKE_INITIALIZER_TAIL_LENGTH);
    }
    // TODO(florian): share code with tail call and lambda invocation.
    // Find bcp.
    static_assert(FRAME_SIZE == 2, "Unexpected frame size");
    ASSERT(STACK_AT(height) == program->frame_marker());
    uint8* return_address = reinterpret_cast<uint8*>(STACK_AT(height + 1));

    int parameter_start = height + FRAME_SIZE + outer_arity;
    // Move the arguments, overwriting the parameters to the function.
    STACK_MOVE(parameter_start, call_arity, call_arity);
    DROP(height + FRAME_SIZE + outer_arity - call_arity);
    CALL_METHOD_WITH_RETURN_ADDRESS(target, return_address);
  OPCODE_END();

  OPCODE_BEGIN_WITH_WIDE(INVOKE_VIRTUAL, stack_offset);
    Object* receiver = STACK_AT(stack_offset);
    word selector_offset = Utils::read_unaligned_uint16(bcp + 2);
    Method target = program->find_method(receiver, selector_offset);
    if (!target.is_valid()) {
      PUSH(receiver);
      PUSH(Smi::from(selector_offset));
      target = program->lookup_failure();
    }
    CALL_METHOD(target, _length_);
  OPCODE_END();

  // The entries of the checked dispatch table for the virtual getter and
  // setter calls don't inline field accessors: they call them, so that the
  // field bytecode of the accessor checks the access.
  // INVOKE_SIZE continues here, too.
  checked_INVOKE_VIRTUAL_GET:
    call_target = checked_field_accessor(program, STACK_AT(0), bcp);
    if (!call_target.is_valid()) goto interpret_INVOKE_VIRTUAL_GET;
    goto CALL_FIELD_ACCESSOR;

  checked_INVOKE_VIRTUAL_SET:
    call_target = checked_field_accessor(program, STACK_AT(1), bcp);
    if (!call_target.is_valid()) goto interpret_INVOKE_VIRTUAL_SET;
    // Fall through.

  CALL_FIELD_ACCESSOR: {
    static_assert(INVOKE_VIRTUAL_GET_LENGTH == INVOKE_VIRTUAL_SET_LENGTH, "Unexpected bytecode length");
    Method target = call_target;
    CALL_METHOD(target, INVOKE_VIRTUAL_GET_LENGTH);
  }

  OPCODE_BEGIN(INVOKE_VIRTUAL_GET);
    Object* receiver = STACK_AT(0);
    word offset = Utils::read_unaligned_uint16(bcp + 1);
    Method target = program->find_method(receiver, offset);
    if (!target.is_valid()) {
      PUSH(receiver);
      PUSH(Smi::from(offset));
      target = program->lookup_failure();
    } else if (target.is_field_accessor()) {
      int field;
      if (target.entry()[0] == LOAD_FIELD_LOCAL) {
        int argument = target.entry()[1];
        // Assert that the argument is the receiver.
        // Since we use the INVOKE_VIRTUAL_GET bytecode only when we call a method without
        //   arguments, this is the only option for a `LOAD_FIELD_LOCAL`.
        ASSERT((argument & 0x0f) == Interpreter::FRAME_SIZE);
        ASSERT(target.entry()[2] == RETURN);
        field = argument >> 4;
      } else {
        // The load_local offset is depending on the frame size.
        static_assert(FRAME_SIZE == 2, "Unexpected frame size");
        ASSERT(target.entry()[0] == LOAD_LOCAL_2);
        ASSERT(target.entry()[1] == LOAD_FIELD);
        field = target.entry()[2];
        ASSERT(target.entry()[3] == RETURN);
      }
      STACK_AT_PUT(0, Instance::cast(receiver)->at(field));
      DISPATCH(INVOKE_VIRTUAL_GET_LENGTH);
    }
    CALL_METHOD(target, INVOKE_VIRTUAL_GET_LENGTH);
  OPCODE_END();

  OPCODE_BEGIN(INVOKE_VIRTUAL_SET);
    Object* receiver = STACK_AT(1);
    word offset = Utils::read_unaligned_uint16(bcp + 1);
    Method target = program->find_method(receiver, offset);
    if (!target.is_valid()) {
      PUSH(receiver);
      PUSH(Smi::from(offset));
      target = program->lookup_failure();
    } else if (target.is_field_accessor() && !ON_PROGRAM_HEAP(receiver)) {
      // Field accessors of objects on the (read-only) program heap take the
      // slow path, where the STORE_FIELD fails.
      // The load_local offsets are depending on the frame size.
      static_assert(FRAME_SIZE == 2, "Unexpected frame size");
      ASSERT(target.entry()[0] == LOAD_LOCAL_3);
      ASSERT(target.entry()[1] == LOAD_LOCAL_3);
      ASSERT(target.entry()[2] == STORE_FIELD);
      int field_index = target.entry()[3];
      ASSERT(target.entry()[4] == RETURN);
      Object* value = STACK_AT(0);
      Instance::cast(receiver)->at_put(field_index, value);
      STACK_AT_PUT(1, value);
      DROP1();
      DISPATCH(INVOKE_VIRTUAL_SET_LENGTH);
    }
    CALL_METHOD(target, INVOKE_VIRTUAL_SET_LENGTH);
  OPCODE_END();

  INVOKE_VIRTUAL_FALLBACK: {
    Object* receiver = POP();
    Method target = program->find_method(receiver, index__);
    if (!target.is_valid()) {
      PUSH(receiver);
      PUSH(Smi::from(index__));
      target = program->lookup_failure();
    }
    CALL_METHOD(target, INVOKE_EQ_LENGTH);
  }

  OPCODE_BEGIN(IDENTICAL);
    Object* a0 = STACK_AT(1);
    Object* a1 = STACK_AT(0);
    if (a0 == a1) {
      STACK_AT_PUT(1, program->true_object());
    } else if (is_double(a0) && is_double(a1)) {
      auto d0 = Double::cast(a0);
      auto d1 = Double::cast(a1);
      STACK_AT_PUT(1, program->boolean(d0->bits() == d1->bits()));
    } else if (is_large_integer(a0) && is_large_integer(a1)) {
      auto l0 = LargeInteger::cast(a0);
      auto l1 = LargeInteger::cast(a1);
      STACK_AT_PUT(1, program->boolean(l0->value() == l1->value()));
    } else if (is_string(a0) && is_string(a1)) {
      auto s0 = String::cast(a0);
      auto s1 = String::cast(a1);
      STACK_AT_PUT(1, program->boolean(s0->compare(s1) == 0));
    } else {
      STACK_AT_PUT(1, program->false_object());
    }
    DROP1();
  OPCODE_END();

  OPCODE_BEGIN(INVOKE_EQ);
    Object* a0 = STACK_AT(1);
    Object* a1 = STACK_AT(0);
    if (a0 == a1) {
      // All identical objects, except for NaNs, are equal to themselves.
      STACK_AT_PUT(1, program->boolean(!(is_double(a0) && isnan(Double::cast(a0)->value()))));
      DROP1();
      DISPATCH(INVOKE_EQ_LENGTH);
    } else if (a0 == program->null_object() || a1 == program->null_object()) {
      STACK_AT_PUT(1, program->false_object());
      DROP1();
      DISPATCH(INVOKE_EQ_LENGTH);
    } else if (are_smis(a0, a1)) {
      word i0 = Smi::value(a0);
      word i1 = Smi::value(a1);
      STACK_AT_PUT(1, program->boolean(i0 == i1));
      DROP1();
      DISPATCH(INVOKE_EQ_LENGTH);
    } else if (int result = compare_numbers(a0, a1)) {
      STACK_AT_PUT(1, program->boolean((result & COMPARE_FLAG_EQUAL) != 0));
      DROP1();
      DISPATCH(INVOKE_EQ_LENGTH);
    }
    PUSH(a0);
    index__ = program->invoke_bytecode_offset(INVOKE_EQ);
    goto INVOKE_VIRTUAL_FALLBACK;
  OPCODE_END();

#define INVOKE_RELATIONAL(opcode, op, bit)                             \
  OPCODE_BEGIN(opcode);                                                \
    Object* a0 = STACK_AT(1);                                          \
    Object* a1 = STACK_AT(0);                                          \
    if (are_smis(a0, a1)) {                                            \
      word i0 = Smi::value(a0);                                        \
      word i1 = Smi::value(a1);                                        \
      STACK_AT_PUT(1, program->boolean(i0 op i1));                     \
      DROP1();                                                         \
      DISPATCH(opcode##_LENGTH);                                       \
    } else if (int result = compare_numbers(a0, a1)) {                 \
      STACK_AT_PUT(1, program->boolean((result & bit) != 0));          \
      DROP1();                                                         \
      DISPATCH(opcode##_LENGTH);                                       \
    }                                                                  \
    PUSH(a0);                                                          \
    index__ = program->invoke_bytecode_offset(opcode);                 \
    goto INVOKE_VIRTUAL_FALLBACK;                                      \
  OPCODE_END();

  INVOKE_RELATIONAL(INVOKE_LT,  <  , COMPARE_FLAG_STRICTLY_LESS)
  INVOKE_RELATIONAL(INVOKE_LTE, <= , COMPARE_FLAG_LESS_EQUAL)
  INVOKE_RELATIONAL(INVOKE_GT,  >  , COMPARE_FLAG_STRICTLY_GREATER)
  INVOKE_RELATIONAL(INVOKE_GTE, >= , COMPARE_FLAG_GREATER_EQUAL)
#undef INVOKE_RELATIONAL

#define INVOKE_ARITHMETIC(opcode, op)                                  \
  OPCODE_BEGIN(opcode);                                                \
    Object* a0 = STACK_AT(1);                                          \
    Object* a1 = STACK_AT(0);                                          \
    if (are_smis(a0, a1)) {                                            \
      word i0 = Smi::value(a0);                                        \
      word i1 = Smi::value(a1);                                        \
      STACK_AT_PUT(1, Smi::from(op(i0, i1)));                          \
      DROP1();                                                         \
      DISPATCH(opcode##_LENGTH);                                       \
    }                                                                  \
    PUSH(a0);                                                          \
    index__ = program->invoke_bytecode_offset(opcode);                 \
    goto INVOKE_VIRTUAL_FALLBACK;                                      \
  OPCODE_END();

  INVOKE_ARITHMETIC(INVOKE_BIT_OR,  bit_or)
  INVOKE_ARITHMETIC(INVOKE_BIT_XOR, bit_xor)
  INVOKE_ARITHMETIC(INVOKE_BIT_AND, bit_and)
#undef INVOKE_ARITHMETIC

#define INVOKE_ARITHMETIC_NO_ZERO(opcode, op)                          \
  OPCODE_BEGIN(opcode);                                                \
    Object* a0 = STACK_AT(1);                                          \
    Object* a1 = STACK_AT(0);                                          \
    /* MIN_SMI / -1 is not a smi. Leave it to the slow path. */        \
    bool min_by_minus_one =                                            \
        a0 == Smi::from(Smi::MIN_SMI_VALUE) && a1 == Smi::from(-1);    \
    if (are_smis(a0, a1) && a1 != Smi::zero() && !min_by_minus_one) {  \
      word i0 = Smi::value(a0);                                        \
      word i1 = Smi::value(a1);                                        \
      STACK_AT_PUT(1, Smi::from(i0 op i1));                            \
      DROP1();                                                         \
      DISPATCH(opcode##_LENGTH);                                       \
    }                                                                  \
    PUSH(a0);                                                          \
    index__ = program->invoke_bytecode_offset(opcode);                 \
    goto INVOKE_VIRTUAL_FALLBACK;                                      \
  OPCODE_END();

  INVOKE_ARITHMETIC_NO_ZERO(INVOKE_DIV, /);
  INVOKE_ARITHMETIC_NO_ZERO(INVOKE_MOD, %)
#undef INVOKE_ARITHMETIC_NO_ZERO

#define INVOKE_ARITHMETIC(opcode, op)                                  \
  OPCODE_BEGIN(opcode);                                                \
    Object* a0 = STACK_AT(1);                                          \
    Object* a1 = STACK_AT(0);                                          \
    Smi* result;                                                       \
    if (op(a0, a1, &result)) {                                         \
      STACK_AT_PUT(1, result);                                         \
      DROP1();                                                         \
      DISPATCH(opcode##_LENGTH);                                       \
    }                                                                  \
    PUSH(a0);                                                          \
    index__ = program->invoke_bytecode_offset(opcode);                 \
    goto INVOKE_VIRTUAL_FALLBACK;                                      \
  OPCODE_END();

#define INVOKE_ARITHMETIC_FP(opcode, op, fop)                          \
  OPCODE_BEGIN(opcode);                                                \
    Object* a0 = STACK_AT(1);                                          \
    Object* a1 = STACK_AT(0);                                          \
    Smi* result;                                                       \
    if (op(a0, a1, &result)) {                                         \
      STACK_AT_PUT(1, result);                                         \
      DROP1();                                                         \
      DISPATCH(opcode##_LENGTH);                                       \
    } else if (Interpreter::are_floats(a0, a1)) {                                   \
      Object* float_object = float_op(process(), a0, a1, fop);         \
      if (float_object) {                                              \
        STACK_AT_PUT(1, float_object);                                 \
        DROP1();                                                       \
        DISPATCH(opcode##_LENGTH);                                     \
      }                                                                \
    }                                                                  \
    PUSH(a0);                                                          \
    index__ = program->invoke_bytecode_offset(opcode);                 \
    goto INVOKE_VIRTUAL_FALLBACK;                                      \
  OPCODE_END();

  INVOKE_ARITHMETIC_FP(INVOKE_ADD, intrinsic_add, &double_add)
  INVOKE_ARITHMETIC_FP(INVOKE_SUB, intrinsic_sub, &double_sub)
  INVOKE_ARITHMETIC_FP(INVOKE_MUL, intrinsic_mul, &double_mul)
  INVOKE_ARITHMETIC(INVOKE_BIT_SHL, intrinsic_shl)
  INVOKE_ARITHMETIC(INVOKE_BIT_SHR, intrinsic_shr)
  INVOKE_ARITHMETIC(INVOKE_BIT_USHR, intrinsic_ushr)
#undef INVOKE_ARITHMETIC

  OPCODE_BEGIN(INVOKE_AT);
    Object* receiver = STACK_AT(1);
    Object* arg = STACK_AT(0);
    Object* value = null;

    if (fast_at(process_, receiver, arg, false, &value)) {
      STACK_AT_PUT(1, value);
      DROP1();
      DISPATCH(INVOKE_AT_LENGTH);
    }
    PUSH(receiver);
    index__ = program->invoke_bytecode_offset(INVOKE_AT);
    goto INVOKE_VIRTUAL_FALLBACK;
  OPCODE_END();

  OPCODE_BEGIN(INVOKE_AT_PUT);
    Object* receiver = STACK_AT(2);
    Object* arg = STACK_AT(1);
    Object* value = STACK_AT(0);

    if (fast_at(process_, receiver, arg, true, &value)) {
      STACK_AT_PUT(2, value);
      DROP1();
      DROP1();
      DISPATCH(INVOKE_AT_PUT_LENGTH);
    }
    PUSH(receiver);
    index__ = program->invoke_bytecode_offset(INVOKE_AT_PUT);
    goto INVOKE_VIRTUAL_FALLBACK;
  OPCODE_END();

  OPCODE_BEGIN(INVOKE_SIZE);
    Object* receiver = STACK_AT(0);
    Smi* result;

    if (fast_size(process_, receiver, &result)) {
      STACK_AT_PUT(0, result);
      DISPATCH(INVOKE_SIZE_LENGTH);
    }
    // Through the dispatch table, which may check field accessors.
    goto *dispatch_table[INVOKE_VIRTUAL_GET];
  OPCODE_END();

  OPCODE_BEGIN(BRANCH);
    bcp += Utils::read_unaligned_uint16(bcp + 1);
    DISPATCH(0);
  OPCODE_END();

  OPCODE_BEGIN(BRANCH_IF_TRUE);
    if (is_true_value(program, POP())) {
      bcp += Utils::read_unaligned_uint16(bcp + 1);
      DISPATCH(0);
    }
  OPCODE_END();

  OPCODE_BEGIN(BRANCH_IF_FALSE);
    if (!is_true_value(program, POP())) {
      bcp += Utils::read_unaligned_uint16(bcp + 1);
      DISPATCH(0);
    }
  OPCODE_END();

  OPCODE_BEGIN(BRANCH_IF_NOT_NULL);
    if (POP() != program->null_object()) {
      bcp += Utils::read_unaligned_uint16(bcp + 1);
      DISPATCH(0);
    }
  OPCODE_END();

  OPCODE_BEGIN(BRANCH_BACK);
    uint8* entry = bcp - Utils::read_unaligned_uint16(bcp + 3);
    bcp -= Utils::read_unaligned_uint16(bcp + 1);
    CHECK_PREEMPT(entry);
    DISPATCH(0);
  OPCODE_END();

  OPCODE_BEGIN(BRANCH_BACK_IF_TRUE);
    if (is_true_value(program, POP())) {
      uint8* entry = bcp - Utils::read_unaligned_uint16(bcp + 3);
      bcp -= Utils::read_unaligned_uint16(bcp + 1);
      CHECK_PREEMPT(entry);
      DISPATCH(0);
    }
  OPCODE_END();

  OPCODE_BEGIN(BRANCH_BACK_IF_FALSE);
    if (!is_true_value(program, POP())) {
      uint8* entry = bcp - Utils::read_unaligned_uint16(bcp + 3);
      bcp -= Utils::read_unaligned_uint16(bcp + 1);
      CHECK_PREEMPT(entry);
      DISPATCH(0);
    }
  OPCODE_END();

  OPCODE_BEGIN(BRANCH_BACK_IF_NOT_NULL);
    if (POP() != program->null_object()) {
      uint8* entry = bcp - Utils::read_unaligned_uint16(bcp + 3);
      bcp -= Utils::read_unaligned_uint16(bcp + 1);
      CHECK_PREEMPT(entry);
      DISPATCH(0);
    }
  OPCODE_END();

  OPCODE_BEGIN(INVOKE_LAMBDA_TAIL);
    B_ARG1(bci_offset)
    // The receiver is a 'Lambda_' with the method id and the captured
    // arguments in its first two fields. The program can store anything into
    // them, so check the receiver, the method id and the number of captured
    // arguments.
    Object* lambda = STACK_AT(bci_offset + FRAME_SIZE);
    if (!is_instance(lambda) ||
        program->instance_fields_for(HeapObject::cast(lambda)->class_id()) < 2) {
      goto PROGRAM_FAILURE;
    }
    Instance* receiver = Instance::cast(lambda);
    Method target = checked_method(program, receiver->at(0));
    if (!target.is_valid() || !target.is_lambda_method()) goto PROGRAM_FAILURE;
    int captured_size = 1;
    Object* argument = receiver->at(1);
    if (is_array(argument)) {
      captured_size = Array::cast(argument)->length();
    }
    // The compiler reserves the stack space for the largest number of
    // captured arguments in the method that invokes the lambda.
    if (captured_size != target.captured_count() ||
        captured_size > target.arity() ||
        sp - limit_ < captured_size + RESERVED_STACK_FOR_CALLS) {
      goto PROGRAM_FAILURE;
    }
    int user_arity = target.arity() - captured_size;
    if (static_cast<int>(bci_offset) < user_arity) {
      PUSH(program->false_object());  // It's not a block.
      PUSH(Smi::from(user_arity));
      PUSH(Smi::from(bci_offset));
      PUSH(Smi::from(program->absolute_bci_from_bcp(target.entry())));
      target = program->code_failure();
      CALL_METHOD(target, INVOKE_LAMBDA_TAIL_LENGTH);
    } else {
      // We are simulating a tail call here.
      // TODO(florian, lau): share this code with the tail call bytecode.
      static_assert(FRAME_SIZE == 2, "Unexpected frame size");
      Object* frame_marker = POP();
      ASSERT(frame_marker == program->frame_marker());
      Object* old_bcp = POP();
      // Shuffle the arguments down, so we get rid of the original receiver on the stack.
      // Also drop the arguments that are too many.
      int extra = bci_offset - user_arity;
      for (int i = bci_offset; i > extra; i--) {
        STACK_AT_PUT(i, STACK_AT(i - 1));
      }
      DROP(extra + 1);
      if (is_array(argument)) {
        Array* arguments = Array::cast(argument);
        for (int i = 0; i < captured_size; i++) {
          PUSH(arguments->at(i));
        }
      } else {
        PUSH(argument);
      }
      CALL_METHOD_WITH_RETURN_ADDRESS(target, old_bcp);
    }
  OPCODE_END();

  OPCODE_BEGIN(PRIMITIVE);
    B_ARG1(primitive_module);
    const int parameter_offset = Interpreter::FRAME_SIZE;
    unsigned primitive_index = Utils::read_unaligned_uint16(bcp + 2);
    // Bounds-checked lookup in the tables of the process' policy. Denied
    // modules are null and take the lookup-failure path below; denied
    // primitives in allowed modules fail with PERMISSION_DENIED.
    const PrimitiveEntry* primitive = process_->policy()->at(primitive_module, primitive_index);
    if (Flags::primitives) printf("[invoking primitive %d::%d]\n", primitive_module, primitive_index);
    if (primitive == null) {
      PUSH(Smi::from(primitive_module));
      PUSH(Smi::from(primitive_index));
      Method target = program->primitive_lookup_failure();
      CALL_METHOD(target, PRIMITIVE_LENGTH);
    } else {
      process_->set_current_bcp(bcp);
      int arity = primitive->arity;
      Primitive::Entry* entry = reinterpret_cast<Primitive::Entry*>(primitive->function);

      sp_ = sp;
      HW_PERF_PRIMITIVE_START(hw_perf_start);
      Object* result = entry(process_, sp + parameter_offset + arity - 1); // Skip the frame.
      HW_PERF_PRIMITIVE_END(hw_perf_start, primitive_module, primitive_index);
      sp = sp_;

      for (int attempts = 1; true; attempts++) {
        if (!Primitive::is_error(result)) goto done;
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
          // The primitive call ends here, as in the other exits (and as in
          // v2_primitive_failed): the retry state and the recoverable
          // marking of the failure (ObjectHeap::leave_primitive) must not
          // outlive it.
          process_->object_heap()->leave_primitive();
          sp = push_error(sp, result, "");
          goto THROW_IMPLEMENTATION;
        }

#ifdef TOIT_GC_LOGGING
        if (attempts == 3) {
          printf("[gc @ %p%s | 3rd time primitive failure %d::%d%s]\n",
              process_, VM::current()->scheduler()->is_boot_process(process_) ? "*" : " ",
              primitive_module, primitive_index,
              malloc_failed ? " (malloc)" : "");
        }
#endif

        sp = gc(sp, malloc_failed, attempts, force_cross_process, "primitive", primitive_module, primitive_index);
        sp_ = sp;
        result = entry(process_, sp + parameter_offset + arity - 1); // Skip the frame.
        sp = sp_;
      }

      CHECK_PROPAGATED_TYPES_PRIMITIVE(primitive_module, primitive_index, sp + parameter_offset + arity - 1, result, true);
      // GC might have taken place in object heap but local "method" is from program heap.
      PUSH(result);
      process_->object_heap()->leave_primitive();
      process_->set_current_bcp(null);
      DISPATCH(PRIMITIVE_LENGTH);

    done:
      CHECK_PROPAGATED_TYPES_PRIMITIVE(primitive_module, primitive_index, sp + parameter_offset + arity - 1, result, false);
      static_assert(FRAME_SIZE == 2, "Unexpected frame size");
      Object* frame_marker = POP();
      ASSERT(frame_marker == program->frame_marker());
      bcp = reinterpret_cast<uint8*>(POP());
      // Discard arguments in callers frame.
      DROP(arity);
      ASSERT(!is_stack_empty());
      PUSH(result);
      process_->object_heap()->leave_primitive();
      CHECK_PROPAGATED_TYPES_RETURN();
      process_->set_current_bcp(null);
      DISPATCH(0);
    }
  OPCODE_END();

  CALL_STACK_OVERFLOW: {
    // The slow path of CALL_METHOD: the stack is too small for the target
    // (or the process is preempted). The call has pushed its frame.
    Method target = call_target;
    HANDLE_STACK_OVERFLOW(target)
    CHECK_PROPAGATED_TYPES_METHOD_ENTRY(target);
    bcp = target.entry();
    DISPATCH(0);
  }

  PREEMPT_AT_BRANCH: {
    // The slow path of CHECK_PREEMPT.
    watermark_ = null;
    preemption_method_header_bcp_ = Method::header_from_entry(preemption_entry);
    static_assert(FRAME_SIZE == 2, "Unexpected frame size");
    PUSH(reinterpret_cast<Object*>(bcp));
    PUSH(program->frame_marker());
    store_stack(sp);
    if (Flags::trace) printf("[preempted from interpretation]\n");
    return Result(Result::PREEMPTED);
  }

  PROGRAM_FAILURE: {
    // The program violated an invariant that the interpreter checks at run
    // time (a malformed block reference, method id, try link, field access
    // or a store into the program heap). Report it as a Toit exception with
    // the bci of the failing instruction. The program_failure entry point
    // never returns (the verifier checks this), so the return address does
    // not matter.
    PUSH(Smi::from(program->absolute_bci_from_bcp(bcp)));
    Method target = program->program_failure();
    CALL_METHOD(target, 0);
  }

  STACK_CORRUPTED: {
    // The stack does not have the shape that the interpreter relies on when
    // unwinding. This can only happen with a malformed program, and the
    // stack cannot be trusted any more, so the process is terminated
    // instead of throwing. 'sp' is still inside the stack.
    print_corrupt_stack(program, bcp);
    store_stack(sp);
    return Result(static_cast<int64>(1));
  }

  THROW_IMPLEMENTATION:
  OPCODE_BEGIN(THROW);
    // Setup for unwinding.
    // The exception is already in TOS.
    // Push the target address (the base), and the marker that this is an exception.
    // The unwind-code will find the first finally and execute it.
    PUSH(to_block(base_));
    PUSH(Smi::from(UNWIND_REASON_WHEN_THROWING_EXCEPTION));
    goto UNWIND_IMPLEMENTATION;
  OPCODE_END();

  OPCODE_BEGIN(RETURN);
    B_ARG1(stack_offset);
    unsigned arity = bcp[2];
    Object* result = STACK_AT(0);
    // Discard expression stack elements.
    DROP(stack_offset);
    // Restore bcp.
    static_assert(FRAME_SIZE == 2, "Unexpected frame size");
    Object* frame_marker = POP();
    ASSERT(frame_marker == program->frame_marker());
    bcp = reinterpret_cast<uint8*>(POP());
    // Discard arguments in callers frame.
    DROP(arity);
    ASSERT(!is_stack_empty());
    PUSH(result);
    CHECK_PROPAGATED_TYPES_RETURN();
    DISPATCH(0);
  OPCODE_END();

  OPCODE_BEGIN(RETURN_NULL);
    B_ARG1(stack_offset);
    unsigned arity = bcp[2];
    // Discard expression stack elements.
    DROP(stack_offset);
    // Restore bcp.
    static_assert(FRAME_SIZE == 2, "Unexpected frame size");
    Object* frame_marker = POP();
    ASSERT(frame_marker == program->frame_marker());
    bcp = reinterpret_cast<uint8*>(POP());
    // Discard arguments in callers frame.
    DROP(arity);
    ASSERT(!is_stack_empty());
    PUSH(program->null_object());
    CHECK_PROPAGATED_TYPES_RETURN();
    DISPATCH(0);
  OPCODE_END();

#define NON_LOCAL_RETURN_impl(arity, height)                                                  \
    /* The frame marker, the return address and the arguments of the */                     \
    /* target frame must be inside the stack. */                                              \
    Object** block_ptr = checked_from_block(STACK_AT(0), sp, height + 1 + FRAME_SIZE + arity);\
    if (block_ptr == null) goto PROGRAM_FAILURE;                                              \
    DROP1();                                                                                  \
    Object* result = POP();                                                                   \
    Object** target_sp = block_ptr + height + 1;                                              \
    PUSH(result);                                                                             \
    PUSH(to_block(target_sp));                                                                \
    /* -1 and -2 are used as markers.*/                                                       \
    static_assert(UNWIND_REASON_WHEN_THROWING_EXCEPTION == -2, "Unexpected unwind reason");   \
    ASSERT(Smi::value(Smi::from(arity << 1)) != -1);                                          \
    ASSERT(Smi::value(Smi::from(arity << 1)) != -2);                                          \
    PUSH(Smi::from(arity << 1));                                                              \
    goto UNWIND_IMPLEMENTATION                                                                \

  OPCODE_BEGIN(NON_LOCAL_RETURN);
    B_ARG1(encoded);
    int arity = encoded & 0x0f;
    int height = encoded >> 4;
    NON_LOCAL_RETURN_impl(arity, height);
  OPCODE_END();

  OPCODE_BEGIN(NON_LOCAL_RETURN_WIDE);
    int arity = Utils::read_unaligned_uint16(bcp + 1);
    uint16 height = Utils::read_unaligned_uint16(bcp + 3);
    NON_LOCAL_RETURN_impl(arity, height);
  OPCODE_END();
#undef NON_LOCAL_RETURN_impl

  OPCODE_BEGIN(NON_LOCAL_BRANCH);
    B_ARG1(height_diff);
    uint32 absolute_bci = Utils::read_unaligned_uint32(bcp + 2);
    Object** target_sp = checked_from_block(STACK_AT(0), sp, height_diff);
    if (target_sp == null || absolute_bci >= static_cast<uword>(program->bytecodes.length())) {
      goto PROGRAM_FAILURE;
    }
    DROP1();
    index__ = 0;
    PUSH(Smi::from(height_diff));
    PUSH(to_block(target_sp));
    auto encoded_bci = Smi::from((absolute_bci << 1) | 1);
    // -1 and -2 are used as markers.
    static_assert(UNWIND_REASON_WHEN_THROWING_EXCEPTION == -2, "Unexpected unwind reason");
    ASSERT(Smi::value(encoded_bci) != -1);
    ASSERT(Smi::value(encoded_bci) != -2);
    PUSH(encoded_bci);
    goto UNWIND_IMPLEMENTATION;
  OPCODE_END();

  OPCODE_BEGIN(LINK);
    static_assert(LINK_REASON_SLOT == 1, "Unexpected reason slot");
    static_assert(LINK_TARGET_SLOT == 2, "Unexpected target slot");
    static_assert(LINK_RESULT_SLOT == 3, "Unexpected result slot");
    PUSH(Smi::from(0xbeef));           // The result of a return (of a normal return),
                                       //   the exception (of a throw), or
                                       //   the method_index and height-difference (of a non-local branch)
    PUSH(Smi::from(-0xdead));          // The target SP of an unwind.
    PUSH(Smi::from(-1));               // Marker how the unwind is entered. Can also contain arity and/or bci.
    PUSH(Smi::from(base_ - try_sp_));  // Chain to the next try_sp_ (see UNLINK below)
    try_sp_ = sp;
  OPCODE_END();

  OPCODE_BEGIN(UNLINK);
    // The link chain must point to an enclosing try (or the base of the
    // stack if there is none).
    Object* chain = STACK_AT(0);
    if (!is_smi(chain)) goto PROGRAM_FAILURE;
    word distance = Smi::value(chain);
    if (distance < 0 || distance > base_ - (sp + 1)) goto PROGRAM_FAILURE;
    DROP1();
    try_sp_ = base_ - distance;
  OPCODE_END();

  UNWIND_IMPLEMENTATION: {
    // The tos indicates how we reached this unwind.
    // If it is '-1', then the finally is part of the normal execution and no
    //   exception, non-local return or non-local branch was encountered. The
    //   top 3 slots are not important and are only used in assert-mode for
    //   verification.
    //
    // If it is '-2', then we have encountered an exception. The target-sp is
    //   in the second slot (and the exception in the third).
    //   This case can be handled similarly to the non-local return case (below).
    //
    // If it is an integer with the last bit set to 0, then it's a non-local
    //   return. The remainder of the top-slot is the arity (which is needed
    //   for the return to pop the arguments when returning). The target-sp is
    //   in the second slot (and the value of the return in the third).
    // Both, the exception and non-local return can be handled similarly.
    //
    // If it is an integer with the last bit set, then it's a non-local branch.
    //   The remainder of the top slot contains the absolute_bci. The second slot the
    //   target-sp, and the third slot the height-difference.
    //   (Which basically adjusts the SP to the height of the loop-entry/exit).
    Object* tos = POP();
    int tos_value = Smi::value(tos);
    if (tos_value == -1) {
      // Leaving the try/finally normally. Just clean up.
      Smi* target = Smi::cast(POP());
      Object* result = POP();
      ASSERT(target == Smi::from(-0xdead));
      ASSERT(result == Smi::from(0xbeef));
      DISPATCH(UNWIND_LENGTH);
    }
    // Find target sp. The target and the reason are written by the
    // interpreter, but the UNWIND at the end of a finally block reads them
    // back from slots of the method's frame.
    Object** target_sp = checked_unwind_target(STACK_AT(0), sp + 2);
    if (target_sp == null || !is_smi(tos)) {
      PUSH(tos);
      goto PROGRAM_FAILURE;
    }
    DROP1();
    Object* result_or_height_diff = POP();

    if (target_sp > try_sp_) {
      // Hit unwind protect.

      // Remember: the try-block is implemented as a 0-argument block call.
      // We want to continue the finally-block as if we had returned from the
      // try-block call. At the end of the finally-block there will be an
      // unwind.
      // Before starting the finally-block we update the link-information (at try_sp_)
      // so that the `unwind` can then proceed accordingly (continuing with the
      // non-local return or exception).
      //
      // Since the implementation of the try-block-call is deterministic we can
      // find the call from the try_sp_. We had pushed 1 for the block-pointer and
      // the `CALL_METHOD` then pushed FRAME_SIZE more entries (including the return
      // address).
      //
      // The unwind now happens in 2 steps:
      // 1. Update the link-information so that the unwind call knows what to do.
      // 2. Simulate a Return op-code from the call. This means popping the BCP and
      //   method from the stack (at the position of the try-call).

      // Set the sp to the point where we had the try-call.
      int block_pointer_slot = 1;
      int frame_size = Interpreter::FRAME_SIZE;
      // The link and the call of the try block must be inside the live part
      // of the stack.
      if (try_sp_ - block_pointer_slot - frame_size < sp ||
          try_sp_ + LINK_RESULT_SLOT >= base_) {
        goto STACK_CORRUPTED;
      }
      sp = try_sp_ - block_pointer_slot - frame_size;
      // Update the link-information.
      int link_offset = try_sp_ - sp;
      STACK_AT_PUT(link_offset + 1, tos);
      STACK_AT_PUT(link_offset + 2, to_block(target_sp));
      STACK_AT_PUT(link_offset + 3, result_or_height_diff);

      // Simulate a return (without replacing the block-pointer with a result,
      // since it's not used anyway).
      static_assert(FRAME_SIZE == 2, "Unexpected frame size");
      // Defensive: the try block must have been called like the compiler
      // does it (LINK; LOAD_BLOCK; INVOKE_BLOCK 1). Otherwise the return
      // address is not where we expect it.
      if (STACK_AT(0) != program->frame_marker() ||
          !program->is_valid_bcp(reinterpret_cast<uint8*>(STACK_AT(1)))) {
        goto STACK_CORRUPTED;
      }
      DROP1();
      bcp = reinterpret_cast<uint8*>(POP());
    } else if (tos_value == UNWIND_REASON_WHEN_THROWING_EXCEPTION ||
               (tos_value & 1) == 0) {
      // An exception or non-local return.
      // Unwind to specific target (not finally block).
      int arity = tos_value == UNWIND_REASON_WHEN_THROWING_EXCEPTION
          ? 0
          : tos_value >> 1;
      static_assert(FRAME_SIZE == 2, "Unexpected frame size");
      // The target frame (marker, return address, arguments) must be on
      // the stack. An exception that is not caught by any try (for example
      // because the program unlinked the last-chance catch clause) has the
      // base of the stack as target.
      if (target_sp + FRAME_SIZE + arity >= base_ ||
          target_sp[0] != program->frame_marker() ||
          !program->is_valid_bcp(reinterpret_cast<uint8*>(target_sp[1]))) {
        goto STACK_CORRUPTED;
      }
      sp = target_sp;
      DROP1();  // The frame marker.
      bcp = reinterpret_cast<uint8*>(POP());
      // Discard arguments in callers frame.
      DROP(arity);
      ASSERT(!is_stack_empty());
      PUSH(result_or_height_diff);
      if (tos_value != UNWIND_REASON_WHEN_THROWING_EXCEPTION) {
        CHECK_PROPAGATED_TYPES_RETURN();
      }
    } else {
      // A non-local branch.
      word absolute_bci = tos_value >> 1;
      if (!is_smi(result_or_height_diff)) goto STACK_CORRUPTED;
      word height_diff = Smi::value(result_or_height_diff);
      if (height_diff < 0 || height_diff >= base_ - target_sp ||
          absolute_bci < 0 || absolute_bci >= program->bytecodes.length()) {
        goto STACK_CORRUPTED;
      }
      sp = target_sp;
      bcp = program->bcp_from_absolute_bci(absolute_bci);
      DROP(height_diff);
    }
    DISPATCH(0);
  }

  OPCODE_BEGIN(UNWIND);
    goto UNWIND_IMPLEMENTATION;
  OPCODE_END();

  OPCODE_BEGIN(HALT);
    B_ARG1(return_code);
    if (return_code == 0) {
      // Push a return value for when we resume from yield.
      PUSH(Smi::from(91));
      static_assert(FRAME_SIZE == 2, "Unexpected frame size");
      PUSH(reinterpret_cast<Object*>(bcp + HALT_LENGTH));
      PUSH(program->frame_marker());
      store_stack(sp);
      if (Flags::trace) printf("[yield from interpretation]\n");
      return Result(Result::YIELDED);
    } else if (return_code == 1) {
      int exit_value = Smi::value(POP());
      static_assert(FRAME_SIZE == 2, "Unexpected frame size");
      PUSH(reinterpret_cast<Object*>(bcp + HALT_LENGTH));
      PUSH(program->frame_marker());
      store_stack(sp);
      if (Flags::trace) printf("[exit interpretation exit_value=%d]\n", exit_value);
      return Result(exit_value);
    } else if (return_code == 2) {
      Object* duration = POP();
      int64 value = 0;
      if (is_smi(duration)) {
        value = Smi::value(duration);
      } else if (is_large_integer(duration)) {
        value = LargeInteger::cast(duration)->value();
      } else {
        FATAL("Cannot handle non-numeric deep sleep argument");
      }
      static_assert(FRAME_SIZE == 2, "Unexpected frame size");
      PUSH(reinterpret_cast<Object*>(bcp + HALT_LENGTH));
      PUSH(program->frame_marker());
      store_stack(sp);
      if (Flags::trace) printf("[exit interpretation]\n");
      return Result(Result::DEEP_SLEEP, value);
    } else {
      ASSERT(return_code == 3);
      static_assert(FRAME_SIZE == 2, "Unexpected frame size");
      PUSH(reinterpret_cast<Object*>(bcp + HALT_LENGTH));
      PUSH(program->frame_marker());
      store_stack(sp);
      if (Flags::trace) printf("[reset interpretation]\n");
      return Result(Result::RESET);
    }
  OPCODE_END();

  OPCODE_BEGIN(INTRINSIC_SMI_REPEAT);
    DROP1();  // Drop last result of calling the block (or initial discardable value).
    Object* current = STACK_AT(0);
    // Load the parameters to Array.do.
    int parameter_offset = 1 + Interpreter::FRAME_SIZE;  // 1 for the `current`.
    Object* block = STACK_AT(parameter_offset + 0);
    Object* end = STACK_AT(parameter_offset + 1);  // This.

    Method target = checked_block_method(program, block, sp);

    // If the block takes the wrong number of arguments, we let the intrinsic fail and
    // continue to the next bytecode (like for primitives). The same is true for
    // malformed arguments; the Toit code then fails.
    if (!target.is_valid() || target.arity() > 2 || !is_smi(current) || !is_smi(end)) {
      DISPATCH(INTRINSIC_SMI_REPEAT_LENGTH);
    }

    // Once we're past the end index, we return from the surrounding method just
    // like primitive calls do.
    word current_value = Smi::value(current);
    if (current_value >= Smi::value(end)) {
      DROP1();
      // Restore bcp.
      static_assert(FRAME_SIZE == 2, "Unexpected frame size");
      Object* frame_marker = POP();
      ASSERT(frame_marker == program->frame_marker());
      bcp = reinterpret_cast<uint8*>(POP());
      // Discard arguments in callers frame.
      DROP1();
      ASSERT(!is_stack_empty());
      STACK_AT_PUT(0, program->null_object());
      CHECK_PROPAGATED_TYPES_RETURN();
      DISPATCH(0);
    }

    // Invoke the given block argument and set it up so we keep executing
    // this bytecode when we return from it.
    STACK_AT_PUT(0, Smi::from(current_value + 1));
    PUSH(block);
    if (target.arity() == 2) PUSH(current);
    CALL_METHOD(target, 0);  // Continue at the same bytecode.
  OPCODE_END();

  OPCODE_BEGIN(INTRINSIC_ARRAY_DO);
    DROP1();  // Drop last result of calling the block (or initial discardable value).
    Object* current_object = STACK_AT(0);
    // Load the parameters to Array.do.
    int parameter_offset = 1 + Interpreter::FRAME_SIZE;  // 1 for the `current`.
    Object* block = STACK_AT(parameter_offset + 0);
    Object* end = STACK_AT(parameter_offset + 1);
    Object* backing_object = STACK_AT(parameter_offset + 2);

    Method target = checked_block_method(program, block, sp);

    // If the block takes the wrong number of arguments, we let the intrinsic fail and
    // continue to the next bytecode (like for primitives). The same is true for
    // malformed arguments; the Toit code then fails.
    if (!target.is_valid() || target.arity() > 2 ||
        !is_smi(current_object) || !is_smi(end) || !is_array(backing_object)) {
      DISPATCH(INTRINSIC_ARRAY_DO_LENGTH);
    }
    word current = Smi::value(current_object);
    Array* backing = Array::cast(backing_object);

    // Once we're past the end index, we return from the surrounding method just
    // like primitive calls do.
    // The 'end' comes from Toit code (`do_ end [block]`), so it is not trusted
    // beyond the length of the backing array.
    if (current >= Smi::value(end) || current >= backing->length() || current < 0) {
      DROP1();
      // Restore bcp.
      static_assert(FRAME_SIZE == 2, "Unexpected frame size");
      Object* frame_marker = POP();
      ASSERT(frame_marker == program->frame_marker());
      bcp = reinterpret_cast<uint8*>(POP());
      // Discard arguments in callers frame.
      DROP(2);
      ASSERT(!is_stack_empty());
      STACK_AT_PUT(0, program->null_object());
      CHECK_PROPAGATED_TYPES_RETURN();
      DISPATCH(0);
    }

    // Invoke the given block argument and set it up so we keep executing
    // this bytecode when we return from it.
    STACK_AT_PUT(0, Smi::from(current + 1));
    PUSH(block);
    if (target.arity() == 2) PUSH(backing->at(current));
    CALL_METHOD(target, 0);  // Continue at the same bytecode.
  OPCODE_END();

  OPCODE_BEGIN(INTRINSIC_HASH_DO);
    // This opcode attempts to implement the hash_do_ method on hash sets and
    // maps.  This mainly consists of iterating over the backing list, skipping
    // instances of Tombstone_.  The backing is a form of skip-list where the
    // Tombstone_ instances can indicate how far to go to find the next entry.
    // We have to update these instances to keep the number of skip operations
    // down.
    // State offsets.
    enum {
      STATE = 0,  // Must be zero and the stack slot must be initialized to null.
      NUMBER_OF_BYTECODE_LOCALS,
    };
    // Parameter offsets.
    enum {
      BLOCK,
      REVERSED,
      STEP,
      COLLECTION,
      NUMBER_OF_ARGUMENTS,
    };
    // On entry to the byte code, the TOS has the result of the previous block
    // invocation or a dummy value.  We discard it.  Next is the location of
    // the previous entry that was handled, or null the first time.
    DROP1();
    // The bytecode should be run on an empty stack.
    ASSERT(STACK_AT(NUMBER_OF_BYTECODE_LOCALS) == program->frame_marker());
    int parameter_offset = NUMBER_OF_BYTECODE_LOCALS + Interpreter::FRAME_SIZE;

    Object* collection_object = STACK_AT(parameter_offset + COLLECTION);
    Object* step_object = STACK_AT(parameter_offset + STEP);
    Object* block = STACK_AT(parameter_offset + BLOCK);
    Method target = checked_block_method(program, block, sp);
    if (!is_instance(collection_object) ||
        program->instance_fields_for(HeapObject::cast(collection_object)->class_id()) <= Instance::MAP_BACKING_INDEX ||
        !is_smi(step_object) ||
        !target.is_valid()) {
      // Let the intrinsic fail. The Toit code then starts from the beginning.
      STACK_AT_PUT(STATE, program->null_object());
      DISPATCH(INTRINSIC_HASH_DO_LENGTH);
    }
    Instance* collection = Instance::cast(collection_object);
    Object* backing = collection->at(Instance::MAP_BACKING_INDEX);
    word step = Smi::value(step_object);
    // Sets step by 1, maps by 2. Any other step could make the iteration
    // loop forever.
    if (step != 1 && step != 2) {
      STACK_AT_PUT(STATE, program->null_object());
      DISPATCH(INTRINSIC_HASH_DO_LENGTH);
    }
    if (program->true_object() == STACK_AT(parameter_offset + REVERSED)) step = -step;
    Object* entry;
    Object* return_value = hash_do(program, sp, STACK_AT(STATE), backing, step, block, &entry);
    if (is_smi(return_value) && Smi::value(return_value) < 0) {
      // Negative Smi means call the block.
      word c = -(Smi::value(return_value) + 1);
      STACK_AT_PUT(STATE, Smi::from(c));
      PUSH(block);
      PUSH(entry);
      if (target.arity() > 2) {
        Object* value;
        bool result = fast_at(process_, backing, Smi::from(c + 1), false, &value);
        // Only fails if the backing was corrupted.
        if (!result) value = program->null_object();
        PUSH(value);
      }
      // Call block, afterwards continue at the same bytecode.
      CALL_METHOD(target, 0);
      UNREACHABLE();
    }
    // We return from the surrounding method just like primitive calls do.
    DROP(NUMBER_OF_BYTECODE_LOCALS);
    // Restore bcp.
    static_assert(FRAME_SIZE == 2, "Unexpected frame size");
    Object* frame_marker = POP();
    ASSERT(frame_marker == program->frame_marker());
    bcp = reinterpret_cast<uint8*>(POP());
    // Discard arguments in callers frame.
    DROP(NUMBER_OF_ARGUMENTS - 1);
    ASSERT(!is_stack_empty());
    STACK_AT_PUT(0, return_value);
    CHECK_PROPAGATED_TYPES_RETURN();
    DISPATCH(0);
  OPCODE_END();

  OPCODE_BEGIN(INTRINSIC_HASH_FIND); {
#if defined(ESP32) && !defined(CONFIG_TOIT_INTERPRETER_HELPERS_IN_IRAM)
    DROP(7);  // NUMBER_OF_ARGUMENTS from Interpreter::hash_find.
    DISPATCH(INTRINSIC_HASH_FIND_LENGTH);
#else
    Method block_to_call(0);
    HashFindAction action;
    Object* result;
    sp = hash_find(sp, program, &action, &block_to_call, &result);
    if (action == kBail) {
      DISPATCH(INTRINSIC_HASH_FIND_LENGTH);
    } else if (action == kRestartBytecode) {
      DISPATCH(0);
    } else if (action == kReturnValue) {
      bcp = reinterpret_cast<uint8*>(POP());
      ASSERT(!is_stack_empty());
      STACK_AT_PUT(0, result);
      CHECK_PROPAGATED_TYPES_RETURN();
      DISPATCH(0);
    } else {
      ASSERT(action == kCallBlockThenRestartBytecode);
      CALL_METHOD(block_to_call, 0);  // Continue at the same bytecode after the block call.
    }
#endif
  }
  OPCODE_END();
}

#undef DISPATCH
#undef DISPATCH_TO
#undef OPCODE_BEGIN
#undef OPCODE_END

Object** Interpreter::hash_find(Object** sp, Program* program, Interpreter::HashFindAction* action_return, Method* block_to_call, Object** result_to_return) {
  // This opcode attempts to implement the find_body_ method on hash sets and
  // maps.  It is best read in conjunction with that method, remembering
  // that the byte code restarts after each block call.  It take three blocks:
  // [not_found] This is called at most once if the entry is not
  //             found.  For methods like `contains` it will not return.  In
  //             other cases it will add a new entry to the backing and
  //             return the position to be entered in the index.  We remember
  //             if we have called this and never call it twice.
  // [rebuild]   This rebuilds the index, usually because it is full.  It
  //             is only called after not_found, and we restart the whole
  //             index search after this.
  // [compare]   This is called to compare two items, one in the collection and
  //             one new key.  It is only called if the low bits of the hash
  //             code match, and we handle common cases where the objects are
  //             equal and of simple types without calling it.  In the case
  //             where this returns true we don't have much work to do.  The
  //             case where it returns false is quite rare and it would be OK
  //             to fall back to Toit code in this case, but we have to
  //             preserve `append_position` which ensures we don't call the
  //             not_found block again.

  // Local variable offsets.  We push zeros onto the stack just before the HASH_FIND
  // bytecode so that it has space for these locals.
  enum {
    STATE = 0,  // Must be zero and the stack slot must be initialized to zero (STATE_START).
    OLD_SIZE,   // Other enum values auto-increment.
    DELETED_SLOT,
    SLOT,
    POSITION,
    SLOT_STEP,
    STARTING_SLOT,
    NUMBER_OF_BYTECODE_LOCALS,  // Must be last.
  };
  // Parameter offsets, correspond to the argument order of hash_find_.
  enum {
    COMPARE             = 0,
    REBUILD             = 1,
    NOT_FOUND           = 2,
    APPEND_POSITION     = 3,
    HASH                = 4,
    KEY                 = 5,
    COLLECTION          = 6,
    NUMBER_OF_ARGUMENTS = 7,  // Must be last.  See also INTRINSIC_HASH_FIND implementation.
  };
  // States.
  enum {
    STATE_START = 0,  // Must be zero - initial value of local variables pushed just before the byte code.
    STATE_NOT_FOUND,
    STATE_REBUILD,
    STATE_AFTER_COMPARE,
  };
  // Return value of find_, coordinate with collections.toit
  static const int APPEND_ = -1;

  static const int INVALID_SLOT = -1;

  // Coordinate constants with collections.toit.
  static const int HASH_SHIFT_ = 12;
  static const int HASH_MASK_ = ((1 << HASH_SHIFT_) - 1);

  // Either the result of the previously called block or (the first time we
  // run the bytecode) a zero.
  Object* block_result = POP();

  // This bytecode should be run with an empty stack.
  ASSERT(STACK_AT(NUMBER_OF_BYTECODE_LOCALS) == program->frame_marker());
  int parameter_offset = NUMBER_OF_BYTECODE_LOCALS + Interpreter::FRAME_SIZE;

  int state = Smi::value(STACK_AT(STATE));
  if (state == STATE_REBUILD) {
    // Store result of calling not_found block.
    STACK_AT_PUT(parameter_offset + APPEND_POSITION, block_result);
    // Ensure we will restart the index search after rebuild.
    STACK_AT_PUT(STATE, Smi::from(STATE_START));
    // Call the rebuild block with old_size as argument.
    Object* rebuild_block = STACK_AT(parameter_offset + REBUILD);
    Method rebuild_target = checked_block_method(program, rebuild_block, sp);
    if (!rebuild_target.is_valid() || rebuild_target.arity() != 2) {
      DROP(NUMBER_OF_BYTECODE_LOCALS - 1);
      *action_return = kBail;
      return sp;
    }
    // Read the old size before pushing: the push shifts the stack offsets.
    Object* old_size = STACK_AT(OLD_SIZE);
    PUSH(rebuild_block);
    PUSH(old_size);
    *block_to_call = rebuild_target;
    *action_return = kCallBlockThenRestartBytecode;
    return sp;
  }

  Object* hash_object = STACK_AT(parameter_offset + HASH);
  Object* collection_object = STACK_AT(parameter_offset + COLLECTION);
  // The collection is the receiver of 'find_body_'. A malformed program
  // could pass something else.
  if (!is_instance(collection_object) ||
      program->instance_fields_for(HeapObject::cast(collection_object)->class_id()) <= Instance::MAP_BACKING_INDEX) {
    DROP(NUMBER_OF_BYTECODE_LOCALS - 1);
    *action_return = kBail;
    return sp;
  }
  Instance* collection = Instance::cast(collection_object);
  // Some safety checking.  We only need this on the first entry (state 0) but we do
  // it again after state 3, where we called the user-provided compare routine, which
  // could mess with our assumptions.
  // We only support small arrays as index_.
  if (state == STATE_START || state == STATE_AFTER_COMPARE) {
    Object* index_spaces_left_object = collection->at(Instance::MAP_SPACES_LEFT_INDEX);
    Object* size_object = collection->at(Instance::MAP_SIZE_INDEX);
    Method not_found_target = checked_block_method(program, STACK_AT(parameter_offset + NOT_FOUND), sp);
    Method rebuild_target   = checked_block_method(program, STACK_AT(parameter_offset + REBUILD), sp);
    Method compare_target   = checked_block_method(program, STACK_AT(parameter_offset + COMPARE), sp);
    if (!is_smi(index_spaces_left_object)
     || !is_smi(hash_object)
     || !is_smi(size_object)
     || !not_found_target.is_valid()
     || !rebuild_target.is_valid()
     || !compare_target.is_valid()
     || not_found_target.arity() != 1
     || rebuild_target.arity() != 2
     || compare_target.arity() != 3) {
      // Let the intrinsic fail and continue to the next bytecode (like for
      // primitives).
      // Leave one value on the stack, which the compiler expects to find as
      // the result of the intrinsic.
      DROP(NUMBER_OF_BYTECODE_LOCALS - 1);
      *action_return = kBail;
      return sp;
    }
  }
  Object* index_object = collection->at(Instance::MAP_INDEX_INDEX);
  word index_mask;
  if (is_array(index_object)) {
    index_mask = Array::cast(index_object)->length() - 1;
    ASSERT(Array::ARRAYLET_SIZE < (Smi::MAX_SMI_VALUE >> HASH_SHIFT_));
  } else {
    bool bail = true;
    if (is_instance(index_object) && HeapObject::cast(index_object)->class_id() == program->large_array_class_id()) {
      Object* size_object = Instance::cast(index_object)->at(Instance::LARGE_ARRAY_SIZE_INDEX);
      if (is_smi(size_object)) {
        index_mask = Smi::value(size_object) - 1;
        bail = false;
      }
    }
    if (bail || index_mask >= (Smi::MAX_SMI_VALUE >> HASH_SHIFT_)) {
      // We don't want to run into number allocation problems when we construct
      // the hash-and-position.  This is basically only an issue on the server
      // in the 32 bit VM - others don't have enough memory to hit it.  Bail out.
      // Leave one value on the stack, which the compiler expects to find as
      // the result of the intrinsic.
      DROP(NUMBER_OF_BYTECODE_LOCALS - 1);
      *action_return = kBail;
      return sp;
    }
  }
  // The index size comes from a field that the program can modify. With a
  // size that isn't a power of two the probing below may never find the
  // starting slot again, and the loop would never end.
  if (index_mask < 0 || !Utils::is_power_of_two(index_mask + 1) || !is_smi(hash_object)) {
    DROP(NUMBER_OF_BYTECODE_LOCALS - 1);
    *action_return = kBail;
    return sp;
  }

  word hash = Smi::value(hash_object);

  if (state == STATE_NOT_FOUND) {
    Object* append_position = block_result;
    // The not-found block returns the position of the new entry. The
    // index_spaces_left_ field may have been changed by the block.
    Object* index_spaces_left_object = collection->at(Instance::MAP_SPACES_LEFT_INDEX);
    if (!is_smi(append_position) || !is_smi(index_spaces_left_object) ||
        !is_smi(STACK_AT(DELETED_SLOT)) || !is_smi(STACK_AT(SLOT))) {
      DROP(NUMBER_OF_BYTECODE_LOCALS - 1);
      *action_return = kBail;
      return sp;
    }
    // Objects on the program heap are shared and read-only. The Toit
    // fallback fails on them.
    if (collection->on_program_heap(process_) ||
        (is_array(index_object) && HeapObject::cast(index_object)->on_program_heap(process_))) {
      DROP(NUMBER_OF_BYTECODE_LOCALS - 1);
      *action_return = kBail;
      return sp;
    }
    STACK_AT_PUT(parameter_offset + APPEND_POSITION, append_position);
    // Update free position in index with new entry.
    word new_hash_and_position = ((Smi::value(append_position) + 1) << HASH_SHIFT_) | (hash & HASH_MASK_);
    ASSERT(Smi::is_valid(new_hash_and_position));
    word deleted_slot = Smi::value(STACK_AT(DELETED_SLOT));
    word index_position;
    if (deleted_slot < 0) {
      // Calculate index for: index_[slot] = new_hash_and_position
      index_position = Smi::value(STACK_AT(SLOT)) & index_mask;
      // index_spaces_left_--
      word index_spaces_left = Smi::value(index_spaces_left_object);
      collection->at_put(Instance::MAP_SPACES_LEFT_INDEX, Smi::from(index_spaces_left - 1));
    } else {
      // Calculate index for: index_[deleted_slot] = new_hash_and_position
      index_position = deleted_slot & index_mask;
    }
    Object* entry = Smi::from(new_hash_and_position);
    if (is_array(index_object)) {
      Array::cast(index_object)->at_put(index_position, entry);
    } else {
      bool success = fast_at(process_, index_object, Smi::from(index_position), true, &entry);
      if (!success) {
        // Only fails if the index was corrupted.
        DROP(NUMBER_OF_BYTECODE_LOCALS - 1);
        *action_return = kBail;
        return sp;
      }
    }
  }

  if (state == STATE_NOT_FOUND ||
      (state == STATE_AFTER_COMPARE && is_true_value(program, block_result))) {
    // We now have an entry in the index for the new entry (we either found one or
    // created one in the STATE_NOT_FOUND code above), so we return the
    // position in the backing to our caller.
    Object* result;
    if (state == STATE_NOT_FOUND) {
      result = Smi::from(APPEND_);
    } else {
      Object* append_position = STACK_AT(parameter_offset + APPEND_POSITION);
      if (is_smi(append_position)) {
        result = Smi::from(APPEND_);
      } else {
        result = STACK_AT(POSITION);
      }
    }
    // Return result.
    DROP(NUMBER_OF_BYTECODE_LOCALS);
    // Restore bcp.
    static_assert(FRAME_SIZE == 2, "Unexpected frame size");
    Object* frame_marker = POP();
    ASSERT(frame_marker == program->frame_marker());
    *result_to_return = result;
    Object* new_bcp = POP();
    // Discard arguments in callers frame.
    DROP(NUMBER_OF_ARGUMENTS - 1);
    PUSH(new_bcp);
    *action_return = kReturnValue;
    return sp;
  }

  // These three must be synced to their local variable stack slots before
  // restarting the byte code.  They are used for normal flow control in the
  // while loop below.
  word slot;
  word slot_step;
  word starting_slot;

  bool increment;
  if (state == STATE_START) {
    // Initial values for the search in the hash index.
    slot = hash & index_mask;
    starting_slot = slot;
    STACK_AT_PUT(DELETED_SLOT, Smi::from(INVALID_SLOT));
    slot_step = 1;
    increment = false;
  } else {
    ASSERT(state == STATE_AFTER_COMPARE);  // State AFTER_COMPARE with false compare result.
    ASSERT(!is_true_value(program, block_result));
    if (!is_smi(STACK_AT(SLOT)) || !is_smi(STACK_AT(STARTING_SLOT)) || !is_smi(STACK_AT(SLOT_STEP))) {
      DROP(NUMBER_OF_BYTECODE_LOCALS - 1);
      *action_return = kBail;
      return sp;
    }
    // We reinitialize these locals from the Toit stack.
    slot          = Smi::value(STACK_AT(SLOT)) & index_mask;
    starting_slot = Smi::value(STACK_AT(STARTING_SLOT));
    slot_step     = Smi::value(STACK_AT(SLOT_STEP));
    increment = true;
  }
  // Look or keep looking through the index.
  while (true) {
    bool exhausted = false;
    if (increment) {
      slot += slot_step;
      slot &= index_mask;
      slot_step++;
      exhausted = (slot == starting_slot);
    }
    increment = true;
    Object* hap;
    bool hap_found = true;
    if (is_array(index_object)) {
      hap = Array::cast(index_object)->at(slot);
    } else {
      hap_found = fast_at(process_, index_object, Smi::from(slot), false, &hap);
    }
    // Don't compare 'hap' with null: the smi 0 (a free slot) is the null
    // pointer.
    if (!hap_found || !is_smi(hap)) {
      // Only happens if the index was corrupted.
      DROP(NUMBER_OF_BYTECODE_LOCALS - 1);
      *action_return = kBail;
      return sp;
    }
    word hash_and_position = Smi::value(hap);
    if (hash_and_position == 0 || exhausted) {
      // Found free slot.
      Object* index_spaces_left_object = collection->at(Instance::MAP_SPACES_LEFT_INDEX);
      if (!is_smi(index_spaces_left_object)) {
        DROP(NUMBER_OF_BYTECODE_LOCALS - 1);
        *action_return = kBail;
        return sp;
      }
      word index_spaces_left = Smi::value(index_spaces_left_object);
      if (index_spaces_left == 0 || exhausted) {
        Object* size_object = collection->at(Instance::MAP_SIZE_INDEX);
        STACK_AT_PUT(OLD_SIZE, size_object);
        STACK_AT_PUT(STATE, Smi::from(STATE_REBUILD)); // Go there if not_found returns.
      } else {
        STACK_AT_PUT(SLOT, Smi::from(slot));
        STACK_AT_PUT(STATE, Smi::from(STATE_NOT_FOUND)); // Go there if not_found returns.
      }
      Object* append_position = STACK_AT(parameter_offset + APPEND_POSITION);
      if (!is_smi(append_position)) {  // If it is null we haven't called not_found yet.
        Object* not_found_block = STACK_AT(parameter_offset + NOT_FOUND);
        // Checked on entry to this state.
        Method not_found_target = checked_block_method(program, not_found_block, sp);
        ASSERT(not_found_target.is_valid());
        PUSH(not_found_block);
        *block_to_call = not_found_target;
        *action_return = kCallBlockThenRestartBytecode;
        return sp;
      } else {
        // Here we already called the not_found block once, so we want to go
        // directly to state NOT_FOUND or REBUILD without a block call.  This
        // is quite rare, so we do the simple solution.  We push the append
        // position as if it had been returned from the block, then restart
        // the byte code to go to the correct place.
        PUSH(append_position);  // Fake block return value.
        *action_return = kRestartBytecode;
        return sp;
      }
    }
    // Found non-free slot.
    Smi* position = Smi::from((hash_and_position >> HASH_SHIFT_) - 1);
    // k := backing_[position]
    Object* backing_object = HeapObject::cast(collection->at(Instance::MAP_BACKING_INDEX));
    Object* k;
    bool success = fast_at(process_, backing_object, position, false, &k);
    if (!success || !is_smi(STACK_AT(DELETED_SLOT))) {
      // Only happens if the index or the backing was corrupted.
      DROP(NUMBER_OF_BYTECODE_LOCALS - 1);
      *action_return = kBail;
      return sp;
    }
    word deleted_slot = Smi::value(STACK_AT(DELETED_SLOT));
    // if deleted_slot is invalid and k is Tombstone_
    if (deleted_slot == INVALID_SLOT && !is_smi(k) && HeapObject::cast(k)->class_id() == program->tombstone_class_id()) {
      STACK_AT_PUT(DELETED_SLOT, Smi::from(slot));
    }
    if ((hash_and_position & HASH_MASK_) == (hash & HASH_MASK_)) {
      if (is_smi(k) || HeapObject::cast(k)->class_id() != program->tombstone_class_id()) {
        // Found hash match.
        // TODO: Handle string and number cases here.
        STACK_AT_PUT(STATE, Smi::from(STATE_AFTER_COMPARE)); // Go there afterwards.
        STACK_AT_PUT(SLOT, Smi::from(slot));
        STACK_AT_PUT(STARTING_SLOT, Smi::from(starting_slot));
        STACK_AT_PUT(SLOT_STEP, Smi::from(slot_step));
        STACK_AT_PUT(POSITION, position);
        Object* compare_block = STACK_AT(parameter_offset + COMPARE);
        // Checked on entry to this state.
        Method compare_target = checked_block_method(program, compare_block, sp);
        ASSERT(compare_target.is_valid());
        Object* key = STACK_AT(parameter_offset + KEY);
        PUSH(compare_block);
        PUSH(key);
        PUSH(k);
        *block_to_call = compare_target;
        *action_return = kCallBlockThenRestartBytecode;
        return sp;
      }
    }
  }  // while(true) loop.
}

} // namespace toit
