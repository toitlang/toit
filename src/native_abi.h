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

// The interface between generated native code and the runtime.
//
// This file is the start of every generated C++ file, so it can't depend on
// anything else in the VM sources. It is used by the VM too, and native.cc
// checks that the layouts in here are the ones the VM uses.
//
// Native code uses the same stack and the same frame layout as the
// interpreter. All Toit frames live on the Toit stack and the C stack stays
// flat, because calls, returns and branches between basic blocks are tail
// calls. This means that the garbage collector, stack growth, tasks and
// unwinding work the way they do for bytecodes. Return addresses are addresses
// of functions, which are declared to have their low bit clear, so they look
// like smis to the garbage collector.
//
// Compile with a compiler that guarantees tail calls.

#ifndef TOIT_NATIVE_ABI_H_
#define TOIT_NATIVE_ABI_H_

// Only the headers that freestanding compilers have. The memory functions are
// used through the builtins, so the code doesn't need the C library headers.
#include <stdint.h>

namespace toit {

class Interpreter;
class Method;
class Object;
class Process;
class Program;
class ProgramImage;

struct NativeContext;

// The 'x' and 'y' parameters are scratch values: The meaning depends on what
// is being called. Generated code passes them on untouched when they aren't
// used, because clearing them would take up code on every jump.
// The top of the stack is always in 't' and the rest is in memory from 'sp' and
// up. This is why the runtime and the stack traces can't look at the stack
// before it has been spilled, and generated code does that before it calls them.
// All the code has the same signature, so not all of it needs everything.
#pragma GCC diagnostic ignored "-Wunused-parameter"
#define NATIVE_PARAMS \
  toit::Object **sp, toit::NativeContext *c, void *x, intptr_t y, toit::Object *t
#define NATIVE_ARGS sp, c, x, y, t

typedef void (*NativeFn)(NATIVE_PARAMS);

// All jumps are tail calls. The generated code needs a compiler that guarantees
// them. The runtime also works with older versions of GCC, which do them when
// they optimize.
#ifndef __has_cpp_attribute
#define __has_cpp_attribute(attribute) 0
#endif
#if __has_cpp_attribute(clang::musttail)
#define NATIVE_TAIL [[clang::musttail]] return
#define NATIVE_GUARANTEES_TAIL_CALLS
#elif __has_cpp_attribute(gnu::musttail)
#define NATIVE_TAIL [[gnu::musttail]] return
#define NATIVE_GUARANTEES_TAIL_CALLS
#elif defined(__clang__)
#error "Native code needs guaranteed tail calls, which Clang has since version 13"
#else
#define NATIVE_TAIL return
#endif

// Loops use this in place of the number of arguments if they never call their
// block. No block takes that many. See 'check_loop_block' in native.cc.
#define NATIVE_CHECK_LOOP_BLOCK 0xff

// Most code runs rarely, so it is optimized for size. Hot code is left alone.
// GCC can only do that by treating the code as if it never runs. That makes some
// programs a lot slower, so it's only done where space is scarce.
#if defined(__clang__)
#define NATIVE_COLD __attribute__((minsize, noinline))
#elif defined(NATIVE_FIRMWARE)
#define NATIVE_COLD __attribute__((cold, noinline))
#else
#define NATIVE_COLD
#endif

// The garbage collector takes the code addresses on the stack for small
// integers, because their lowest bit is clear. It is set in the addresses of
// Thumb functions.
#ifdef __thumb__
#error "Native code must be compiled for ARM mode (-marm)"
#endif

// All the functions that have their address on the stack.
#define NATIVE_ON_STACK __attribute__((aligned(2)))

// Code addresses and tagged values are all words to the generated code.
#define NATIVE_ADDRESS(label) reinterpret_cast<void*>(&label)
#define NATIVE_OBJECT(value) reinterpret_cast<toit::Object*>(value)
#define NATIVE_WORD(object) reinterpret_cast<intptr_t>(object)
#define NATIVE_FRAME_MARKER NATIVE_OBJECT(toit::NATIVE_FRAME_MARKER_VALUE)
#define NATIVE_FN(object) reinterpret_cast<toit::NativeFn>(object)

// Keeps the compiler from combining the stores on either side of this into a
// paired store. A value that is loaded right after a paired store takes much
// longer to get on some CPUs, and arguments are loaded right after the call.
#define NATIVE_SPLIT_STORES() __asm__ volatile("" : : : "memory")

#define NATIVE_LIKELY(x) __builtin_expect(!!(x), 1)
#define NATIVE_UNLIKELY(x) __builtin_expect(!!(x), 0)

// Keeps a function around for the tables, which are written in assembler
// to use offsets. Pointers would take up twice the space, and the executable
// would need a relocation for each of them when it is loaded.
#define NATIVE_USED(fn) static void fn(NATIVE_PARAMS) __attribute__((used))

#if defined(__APPLE__)
#define NATIVE_TABLE_SECTION ".section __TEXT,__const\n"
#else
#define NATIVE_TABLE_SECTION ".section .rodata\n"
#endif

// Offsets to code are relative to where they are stored. Zero means that
// there is no code.
inline NativeFn native_code_at(const int32_t* offset) {
  if (*offset == 0) return nullptr;
  return reinterpret_cast<NativeFn>(reinterpret_cast<intptr_t>(offset) + *offset);
}

static const uint16_t NATIVE_NO_SELECTOR = 0xffff;

struct NativeProgram {
  uint32_t abi;
  intptr_t bytecodes_length;
  // The code for each record in the pruned bytecodes: the methods and the
  // targets of non-local branches. The task start is where tasks begin, in the
  // middle of the entry task method.
  const int32_t* code;
  int code_count;
  const int32_t* task_start;
  // The dispatch table, and the selector that each of its entries is for. The
  // entries that aren't in use have NATIVE_NO_SELECTOR.
  const NativeFn* dispatch_table;
  const uint16_t* selectors;
  int dispatch_length;
  // The places calls return to, used for stack traces. They are sorted by
  // bci, and the entries are offsets, relative to themselves, to the code.
  const int32_t* returns;
  // The distance from one bci to the next, as LEB128 encoded numbers.
  const uint8_t* return_deltas;
  int return_count;
  // The program is an image that has to be relocated when it is loaded. Most
  // of it is padding, so the chunks that are all zeros aren't stored. The ranges
  // are pairs with the number of chunks to skip and the number to read. The
  // uuid is the id of the program. The bundle only has what stack traces need.
  const uint8_t* uuid;
  const uint8_t* image;
  int image_size;
  const int32_t* image_ranges;
  int image_range_count;
  const uint8_t* bundle;
  int bundle_size;
  // Whether this is the system program that the executable boots from.
  bool is_system;
};

struct NativeContext {
  Interpreter* interpreter;
  Process* process;
  Program* program;
  const NativeProgram* native;
  Object* null_object;
  Object* true_object;
  Object* false_object;
  Object* frame_marker;
  Object** literals;
  Object** globals;
  // These are fields in the interpreter. It's just as
  // fast to go through them, because they are indirect anyway.
  Object*** watermark;
  Object*** base;
  Object*** try_sp;
  uintptr_t remembered_set_bias;
  // Where new objects go. Space runs out when the top gets to the limit.
  uintptr_t* allocation_top;
  uintptr_t* allocation_limit;
  uintptr_t chunk_end_sentinel;
  Object* double_header;
  unsigned lazy_initializer_class_id;
  int large_array_class_id;
  void* result;
};

static const int NATIVE_SMI_TAG_SIZE = 1;
static const uintptr_t NATIVE_HEAP_TAG = 1;
static const uintptr_t NATIVE_FRAME_MARKER_VALUE = 3;
static const uintptr_t NATIVE_NON_SMI_TAG_MASK = 3;
static const int NATIVE_CLASS_TAG_MASK = 15;
static const int NATIVE_CLASS_ID_OFFSET = 5;
static const int NATIVE_INSTANCE_TAG = 2;
static const int NATIVE_DOUBLE_TAG = 4;
static const int NATIVE_ARRAY_TAG = 0;
static const int NATIVE_ARRAYLET_SIZE = 500;
static const int NATIVE_BLOCK_SALT = 0x01020304;
static const int NATIVE_CARD_SIZE_LOG_2 = 5 + (sizeof(void*) == 8 ? 3 : 2);
static const uint8_t NATIVE_NEW_SPACE_POINTERS = 1;

inline uintptr_t native_bits(Object* object) { return reinterpret_cast<uintptr_t>(object); }

inline bool native_is_smi(Object* object) { return (native_bits(object) & 1) == 0; }

inline Object* native_smi(intptr_t value) {
  return reinterpret_cast<Object*>(static_cast<uintptr_t>(value) << NATIVE_SMI_TAG_SIZE);
}

inline intptr_t native_smi_value(Object* smi) {
  return reinterpret_cast<intptr_t>(smi) >> NATIVE_SMI_TAG_SIZE;
}

inline Object** native_word_address(Object* object, int index) {
  return reinterpret_cast<Object**>(native_bits(object) - NATIVE_HEAP_TAG +
                                    static_cast<uintptr_t>(index) * sizeof(void*));
}

inline bool native_is_heap_object(Object* object) {
  return (native_bits(object) & NATIVE_NON_SMI_TAG_MASK) == NATIVE_HEAP_TAG;
}

inline intptr_t native_header(Object* object) {
  return native_smi_value(*native_word_address(object, 0));
}

inline bool native_has_class_tag(Object* object, int tag) {
  return native_is_heap_object(object) && (native_header(object) & NATIVE_CLASS_TAG_MASK) == tag;
}

inline bool native_is_instance(Object* object) {
  return native_has_class_tag(object, NATIVE_INSTANCE_TAG);
}
inline bool native_is_double(Object* object) {
  return native_has_class_tag(object, NATIVE_DOUBLE_TAG);
}

// For objects that are known not to be smis.
inline unsigned native_heap_class_id(Object* object) {
  return static_cast<unsigned>(native_header(object) >> NATIVE_CLASS_ID_OFFSET);
}

inline unsigned native_class_id(Object* object, unsigned smi_class_id) {
  return native_is_smi(object) ? smi_class_id : native_heap_class_id(object);
}

inline bool native_is_between(unsigned id, unsigned first, unsigned last) {
  return id - first <= last - first;
}

inline Object* native_field(Object* instance, int index) {
  return *native_word_address(instance, index + 1);
}

inline void native_set_field_no_barrier(Object* instance, int index, Object* value) {
  *native_word_address(instance, index + 1) = value;
}

inline void native_set_field(NativeContext* c, Object* instance, int index, Object* value) {
  uintptr_t card = native_bits(instance) >> NATIVE_CARD_SIZE_LOG_2;
  *reinterpret_cast<uint8_t*>(card + c->remembered_set_bias) = NATIVE_NEW_SPACE_POINTERS;
  *native_word_address(instance, index + 1) = value;
}

// The out-of-line parts of native code. Each one finishes by tail calling
// the code that should run next. Returning means that the process has
// stopped running and that the result is in the context.
class NativeRuntime {
 public:
  // Registers the program that this executable has been compiled from.
  static int register_program(const NativeProgram* program);
  static const NativeProgram* registered_program(bool is_system);

  // Runs the current process if it is running the registered program.
  // The result is an Interpreter::Result, which is not known in here.
  static bool run(Interpreter* interpreter, void* result);

  // Relocates the image of the program into new memory.
  static ProgramImage load_image(const NativeProgram* program);
  // Returns the image of the program with the given id. It is
  // invalid if the id isn't for one of the programs in this executable.
  static ProgramImage load_image_with_id(const uint8_t* id);

  // The native side of the interface that the engines implement. See
  // interpreter.h.
  static Object* start_address(Program* program, uint8_t* bcp);
  static int return_bci(Program* program, uint8_t* address);
  static int method_bci(Program* program, uint8_t* header);

  static void stack_overflow(NATIVE_PARAMS);
  static void preempt(NATIVE_PARAMS);
  static void primitive(NATIVE_PARAMS);
  static void throw_exception(NATIVE_PARAMS);
  static void unwind(NATIVE_PARAMS);
  static void non_local_return(NATIVE_PARAMS);
  static void non_local_branch(NATIVE_PARAMS);
  static void allocate(NATIVE_PARAMS);
  static void binary(NATIVE_PARAMS);
  static void at(NATIVE_PARAMS);
  static void at_put(NATIVE_PARAMS);
  static void size(NATIVE_PARAMS);
  static void virtual_fallback(NATIVE_PARAMS);
  // The empty slots of the generated dispatch tables. This is the only part of
  // the runtime that is called with the top of the stack in 't'.
  static void virtual_missing(NATIVE_PARAMS);
  static void as_failure(NATIVE_PARAMS);
  static void code_failure(NATIVE_PARAMS);
  static void block_failure(NATIVE_PARAMS);
  static void block_arguments(NATIVE_PARAMS);
  static void program_failure(NATIVE_PARAMS);
  static void primitive_failure(NATIVE_PARAMS);
  static void lambda_tail(NATIVE_PARAMS);
  static void initializer_tail(NATIVE_PARAMS);
  static void load_global_dynamic(NATIVE_PARAMS);
  static void store_global_dynamic(NATIVE_PARAMS);
  static void hash_do(NATIVE_PARAMS);
  static void pending_exception(NATIVE_PARAMS);

  // These are for the rare cases that don't run any Toit code, so native code
  // calls them and carries on. They work on the stack in memory and return
  // the new top of the stack, which can move, or null for an exception.
  static Object** int_arithmetic(Object** sp, NativeContext* c, int opcode);
  static Object** push_double(Object** sp, NativeContext* c, double value);
  static void halt(NATIVE_PARAMS);
  static void illegal(NATIVE_PARAMS);

  static Object* identical(NativeContext* c, Object* a, Object* b);
  static bool is_interface(NativeContext* c, Object* value, intptr_t offset);

  static Object** from_block(NativeContext* c, Object* block) {
    return *c->base - (native_smi_value(block) - NATIVE_BLOCK_SALT);
  }

  static Object* to_block(NativeContext* c, Object** pointer) {
    return native_smi(*c->base - pointer + NATIVE_BLOCK_SALT);
  }

  static Object** watermark(NativeContext* c) {
    return __atomic_load_n(c->watermark, __ATOMIC_RELAXED);
  }

  static bool needs_stack_check(NativeContext* c, Object** sp, int height) {
    // We only need to see preemption requests eventually.
    return sp - height < watermark(c);
  }

  static bool is_preempted(NativeContext* c) {
    return watermark(c) == reinterpret_cast<Object**>(UINTPTR_MAX);
  }

  static void link(NativeContext* c, Object** sp) {
    // The result, the target, the reason, and the chain.
    sp[3] = native_smi(0xbeef);
    sp[2] = native_smi(-0xdead);
    sp[1] = native_smi(-1);
    sp[0] = native_smi(*c->base - *c->try_sp);
    *c->try_sp = sp;
  }

  static void unlink(NativeContext* c, Object* chain) {
    *c->try_sp = *c->base - native_smi_value(chain);
  }

 private:
  struct OverflowResult {
    Object** sp;
    int state;
  };
  struct HashDoResult {
    Object* result;
    Object* entry;
  };
  static HashDoResult hash_do_step(NativeContext* c, Object* current, Object* backing, intptr_t step,
                                   Object* block);
  static OverflowResult handle_overflow(NativeContext* c, Object** sp, Method target);
  static Object* binary_result(NativeContext* c, Object* a0, Object* a1, int bytecode);
  // A smi that is zero looks like a null pointer, so that can't mean failure.
  // The flag is a word, because compilers can clear the padding after a bool
  // and then load all of it, which stalls until the stores are done.
  struct ValueResult {
    Object* value;
    intptr_t is_done;
  };
  static ValueResult at_result(NativeContext* c, Object* receiver, Object* index, Object* value,
                               bool is_put);
  static ValueResult size_result(NativeContext* c, Object* receiver);
  static NativeFn find_entry(const NativeProgram* native, int bci);
  static void call(NativeContext* c, Object** sp, void* next, Method target);
};

inline Object* native_pop(Object*** sp, Object** t) {
  Object* result = *t;
  *t = *((*sp)++);
  return result;
}

#define PUSH(o)        \
  do {                 \
    Object* _o_ = (o); \
    *(--sp) = t;       \
    t = _o_;           \
  } while (false)
#define POP() native_pop(&sp, &t)
#define DROP(n)        \
  do {                 \
    if ((n) != 0) {    \
      t = sp[(n) - 1]; \
      sp += (n);       \
    }                  \
  } while (false)
#define STACK_AT(n) ((n) == 0 ? t : sp[(n) - 1])
#define STACK_AT_PUT(n, o) \
  do {                     \
    Object* _o_ = (o);     \
    if ((n) == 0)          \
      t = _o_;             \
    else                   \
      sp[(n) - 1] = _o_;   \
  } while (false)
// Removes n elements and pushes a new one.
#define DROP_PUSH(n, o) \
  do {                  \
    Object* _o_ = (o);  \
    sp += (n) - 1;      \
    t = _o_;            \
  } while (false)
// Moves the top of the stack to memory and back.
#define SPILL() (*(--sp) = t)
#define RELOAD() (t = *(sp++))

#define NATIVE_COMPARE_SMIS(a, op, b) (NATIVE_WORD(a) op NATIVE_WORD(b))
#define NATIVE_COMPARE_INTS(are_smis, a, op, b) \
  (NATIVE_LIKELY(are_smis) ? NATIVE_COMPARE_SMIS(a, op, b) : (native_int_value(a) op native_int_value(b)))
#define NATIVE_BOOLEAN(condition) ((condition) ? c->true_object : c->false_object)

static const int NATIVE_DOUBLE_SIZE = sizeof(void*) + sizeof(double);
static const int NATIVE_STRING_LENGTH_SENTINEL = 65535;

inline double native_double_value(Object* object) {
  double result;
  __builtin_memcpy(&result, native_word_address(object, 1), sizeof(double));
  return result;
}

inline void native_set_double_value(Object* object, double value) {
  __builtin_memcpy(native_word_address(object, 1), &value, sizeof(double));
}

inline bool native_are_doubles(Object* a, Object* b) {
  return native_is_double(a) && native_is_double(b);
}

// Boxes a value in new space. If there is no room, the runtime has to do it.
inline bool native_box_double(NativeContext* c, double value, Object** result) {
  uintptr_t top = *c->allocation_top;
  if (*c->allocation_limit - top <= NATIVE_DOUBLE_SIZE) return false;
  uintptr_t end = top + NATIVE_DOUBLE_SIZE;
  *c->allocation_top = end;
  // The header of the next object goes here, so it must have the same type.
  *reinterpret_cast<Object**>(end) = NATIVE_OBJECT(c->chunk_end_sentinel);
  Object* box = reinterpret_cast<Object*>(top + NATIVE_HEAP_TAG);
  *native_word_address(box, 0) = c->double_header;
  __builtin_memcpy(native_word_address(box, 1), &value, sizeof(double));
  *result = box;
  return true;
}

// Strings have their content in the object, unless they are very long.
inline int native_string_length(Object* string) {
  // The hash code and the length take up half a word each.
  if (sizeof(void*) == 4) return reinterpret_cast<uint16_t*>(native_word_address(string, 1))[1];
  return reinterpret_cast<int32_t*>(native_word_address(string, 1))[1];
}

inline bool native_string_size(Object* string, Object** result) {
  int length = native_string_length(string);
  if (length == NATIVE_STRING_LENGTH_SENTINEL) return false;
  *result = native_smi(length);
  return true;
}

// Only ASCII characters are this simple. The rest are left to the primitive.
inline bool native_string_at(NativeContext* /*c*/, Object* string, Object* index, Object** result) {
  if (!native_is_smi(index)) return false;
  int length = native_string_length(string);
  if (length == NATIVE_STRING_LENGTH_SENTINEL) return false;
  uintptr_t n = static_cast<uintptr_t>(native_smi_value(index));
  if (n >= static_cast<uintptr_t>(length)) return false;
  uint8_t character = reinterpret_cast<uint8_t*>(native_word_address(string, 2))[n];
  if (character > 0x7f) return false;
  *result = native_smi(character);
  return true;
}

// The rare cases that don't run any Toit code are plain calls. If the compiler
// knew about that, it would save registers on entry to the function, also when
// the call isn't made, so the stubs save everything and it looks like an
// instruction. The result is the new stack pointer.
#define NATIVE_STRINGIFY_(x) #x
#define NATIVE_STRINGIFY(x) NATIVE_STRINGIFY_(x)
#define NATIVE_SYMBOL(name) NATIVE_STRINGIFY(__USER_LABEL_PREFIX__) #name

#if defined(__aarch64__)

// The stubs don't save x18, because it is reserved on some platforms.
#if defined(__APPLE__)
#define NATIVE_STUB_CLOBBERS "x16", "x17", "cc", "memory"
#else
#define NATIVE_STUB_CLOBBERS "x16", "x17", "x18", "cc", "memory"
#endif

inline __attribute__((always_inline)) Object** native_call_int_stub(Object** sp_, NativeContext* c_, intptr_t opcode) {
  register Object** r0 __asm__("x0") = sp_;
  register NativeContext* r1 __asm__("x1") = c_;
  register intptr_t r2 __asm__("x2") = opcode;
  __asm__ volatile("mov x16, x30\n"
                   "bl " NATIVE_SYMBOL(toit_native_int_stub) "\n"
                   "mov x30, x16\n"
                   : "+r"(r0) : "r"(r1), "r"(r2) : NATIVE_STUB_CLOBBERS);
  return r0;
}

inline __attribute__((always_inline)) Object** native_call_double_stub(Object** sp_, NativeContext* c_, double value) {
  register Object** r0 __asm__("x0") = sp_;
  register NativeContext* r1 __asm__("x1") = c_;
  register double d0 __asm__("d0") = value;
  __asm__ volatile("mov x16, x30\n"
                   "bl " NATIVE_SYMBOL(toit_native_double_stub) "\n"
                   "mov x30, x16\n"
                   : "+r"(r0) : "r"(r1), "w"(d0) : NATIVE_STUB_CLOBBERS);
  return r0;
}

#elif defined(__riscv)

inline __attribute__((always_inline)) Object** native_call_int_stub(Object** sp_, NativeContext* c_, intptr_t opcode) {
  register Object** r0 __asm__("a0") = sp_;
  register NativeContext* r1 __asm__("a1") = c_;
  register intptr_t r2 __asm__("a2") = opcode;
  __asm__ volatile("mv t6, ra\n"
                   "call " NATIVE_SYMBOL(toit_native_int_stub) "\n"
                   "mv ra, t6\n"
                   : "+r"(r0) : "r"(r1), "r"(r2) : "t6", "memory");
  return r0;
}

#if defined(__riscv_float_abi_double)

// Doubles are passed in a floating-point register.
inline __attribute__((always_inline)) Object** native_call_double_stub(Object** sp_, NativeContext* c_, double value) {
  register Object** r0 __asm__("a0") = sp_;
  register NativeContext* r1 __asm__("a1") = c_;
  register double f0 __asm__("fa0") = value;
  __asm__ volatile("mv t6, ra\n"
                   "call " NATIVE_SYMBOL(toit_native_double_stub) "\n"
                   "mv ra, t6\n"
                   : "+r"(r0) : "r"(r1), "f"(f0) : "t6", "memory");
  return r0;
}

#elif __riscv_xlen == 64

// Without floating-point registers, doubles are passed in an integer register.
inline __attribute__((always_inline)) Object** native_call_double_stub(Object** sp_, NativeContext* c_, double value) {
  uint64_t bits;
  __builtin_memcpy(&bits, &value, sizeof(value));
  register Object** r0 __asm__("a0") = sp_;
  register NativeContext* r1 __asm__("a1") = c_;
  register uint64_t r2 __asm__("a2") = bits;
  __asm__ volatile("mv t6, ra\n"
                   "call " NATIVE_SYMBOL(toit_native_double_stub) "\n"
                   "mv ra, t6\n"
                   : "+r"(r0) : "r"(r1), "r"(r2) : "t6", "memory");
  return r0;
}

#else

// Doubles are passed in a pair of integer registers.
inline __attribute__((always_inline)) Object** native_call_double_stub(Object** sp_, NativeContext* c_, double value) {
  uint32_t words[2];
  __builtin_memcpy(words, &value, sizeof(value));
  register Object** r0 __asm__("a0") = sp_;
  register NativeContext* r1 __asm__("a1") = c_;
  register uint32_t r2 __asm__("a2") = words[0];
  register uint32_t r3 __asm__("a3") = words[1];
  __asm__ volatile("mv t6, ra\n"
                   "call " NATIVE_SYMBOL(toit_native_double_stub) "\n"
                   "mv ra, t6\n"
                   : "+r"(r0) : "r"(r1), "r"(r2), "r"(r3) : "t6", "memory");
  return r0;
}

#endif  // __riscv_float_abi_double

#elif defined(__x86_64__)

// The code doesn't have frames, so it can have things in the red zone.
inline __attribute__((always_inline)) Object** native_call_int_stub(Object** sp_, NativeContext* c_, intptr_t opcode) {
  Object** result;
  __asm__ volatile("lea -128(%%rsp), %%rsp\n"
                   "call " NATIVE_SYMBOL(toit_native_int_stub) "\n"
                   "lea 128(%%rsp), %%rsp\n"
                   : "=a"(result) : "D"(sp_), "S"(c_), "d"(opcode) : "cc", "memory");
  return result;
}

inline __attribute__((always_inline)) Object** native_call_double_stub(Object** sp_, NativeContext* c_, double value) {
  Object** result;
  __asm__ volatile("lea -128(%%rsp), %%rsp\n"
                   "call " NATIVE_SYMBOL(toit_native_double_stub) "\n"
                   "lea 128(%%rsp), %%rsp\n"
                   : "=a"(result) : "D"(sp_), "S"(c_), "Yz"(value) : "cc", "memory");
  return result;
}

#elif defined(__arm__)

// The call keeps the link register in r12, which the stub saves.
inline __attribute__((always_inline)) Object** native_call_int_stub(Object** sp_, NativeContext* c_, intptr_t opcode) {
  register Object** r0 __asm__("r0") = sp_;
  register NativeContext* r1 __asm__("r1") = c_;
  register intptr_t r2 __asm__("r2") = opcode;
  __asm__ volatile("mov r12, lr\n"
                   "bl " NATIVE_SYMBOL(toit_native_int_stub) "\n"
                   "mov lr, r12\n"
                   : "+r"(r0) : "r"(r1), "r"(r2) : "r12", "cc", "memory");
  return r0;
}

#if defined(__ARM_PCS_VFP)

// Doubles are passed in a floating-point register.
inline __attribute__((always_inline)) Object** native_call_double_stub(Object** sp_, NativeContext* c_, double value) {
  register Object** r0 __asm__("r0") = sp_;
  register NativeContext* r1 __asm__("r1") = c_;
  register double d0 __asm__("d0") = value;
  __asm__ volatile("mov r12, lr\n"
                   "bl " NATIVE_SYMBOL(toit_native_double_stub) "\n"
                   "mov lr, r12\n"
                   : "+r"(r0) : "r"(r1), "w"(d0) : "r12", "cc", "memory");
  return r0;
}

#else

// Doubles are passed in a pair of integer registers.
inline __attribute__((always_inline)) Object** native_call_double_stub(Object** sp_, NativeContext* c_, double value) {
  uint32_t words[2];
  __builtin_memcpy(words, &value, sizeof(value));
  register Object** r0 __asm__("r0") = sp_;
  register NativeContext* r1 __asm__("r1") = c_;
  register uint32_t r2 __asm__("r2") = words[0];
  register uint32_t r3 __asm__("r3") = words[1];
  __asm__ volatile("mov r12, lr\n"
                   "bl " NATIVE_SYMBOL(toit_native_double_stub) "\n"
                   "mov lr, r12\n"
                   : "+r"(r0) : "r"(r1), "r"(r2), "r"(r3) : "r12", "cc", "memory");
  return r0;
}

#endif  // __ARM_PCS_VFP

#elif defined(__i386__)

// The stubs take their arguments in registers: the stack pointer in eax, the
// context in edx, and the opcode or the low word of the double in ecx, and
// the high word of the double in esi. The x87 registers can't hold values
// across the call.
#define NATIVE_X87_CLOBBERS "st", "st(1)", "st(2)", "st(3)", "st(4)", "st(5)", "st(6)", "st(7)"

inline __attribute__((always_inline)) Object** native_call_int_stub(Object** sp_, NativeContext* c_, intptr_t opcode) {
  Object** result;
  __asm__ volatile("call " NATIVE_SYMBOL(toit_native_int_stub) "\n"
                   : "=a"(result) : "a"(sp_), "d"(c_), "c"(opcode) : "cc", "memory", NATIVE_X87_CLOBBERS);
  return result;
}

inline __attribute__((always_inline)) Object** native_call_double_stub(Object** sp_, NativeContext* c_, double value) {
  uint32_t words[2];
  __builtin_memcpy(words, &value, sizeof(value));
  Object** result;
  __asm__ volatile("call " NATIVE_SYMBOL(toit_native_double_stub) "\n"
                   : "=a"(result) : "a"(sp_), "d"(c_), "c"(words[0]), "S"(words[1])
                   : "cc", "memory", NATIVE_X87_CLOBBERS);
  return result;
}

#endif

#define NATIVE_RUNTIME_CALL(call)                                \
  do {                                                           \
    SPILL();                                                     \
    Object** _sp_ = (call);                                      \
    if (NATIVE_UNLIKELY(_sp_ == nullptr)) {                      \
      NATIVE_TAIL NativeRuntime::pending_exception(NATIVE_ARGS); \
    }                                                            \
    sp = _sp_;                                                   \
    RELOAD();                                                    \
  } while (false)

inline bool native_are_smis(Object* a, Object* b) {
  return ((native_bits(a) | native_bits(b)) & 1) == 0;
}

// These expect smis and return false if the result doesn't fit in a smi.
inline bool native_add(Object* a, Object* b, Object** result) {
  intptr_t sum = 0;
  if (NATIVE_UNLIKELY(__builtin_add_overflow(reinterpret_cast<intptr_t>(a), reinterpret_cast<intptr_t>(b), &sum)))
    return false;
  *result = reinterpret_cast<Object*>(sum);
  return true;
}

inline bool native_sub(Object* a, Object* b, Object** result) {
  intptr_t difference;
  if (NATIVE_UNLIKELY(__builtin_sub_overflow(reinterpret_cast<intptr_t>(a), reinterpret_cast<intptr_t>(b),
                             &difference)))
    return false;
  *result = reinterpret_cast<Object*>(difference);
  return true;
}

inline bool native_mul(Object* a, Object* b, Object** result) {
  intptr_t product = 0;
  if (NATIVE_UNLIKELY(__builtin_mul_overflow(reinterpret_cast<intptr_t>(a), reinterpret_cast<intptr_t>(b) >> 1,
                             &product)))
    return false;
  *result = reinterpret_cast<Object*>(product);
  return true;
}

inline bool native_bit_and(Object* a, Object* b, Object** result) {
  *result = reinterpret_cast<Object*>(native_bits(a) & native_bits(b));
  return true;
}

inline bool native_bit_or(Object* a, Object* b, Object** result) {
  *result = reinterpret_cast<Object*>(native_bits(a) | native_bits(b));
  return true;
}

inline bool native_bit_xor(Object* a, Object* b, Object** result) {
  *result = reinterpret_cast<Object*>(native_bits(a) ^ native_bits(b));
  return true;
}

inline bool native_shift_is_small(Object* bits) {
  return static_cast<uintptr_t>(native_smi_value(bits)) < sizeof(void*) * 8;
}

inline bool native_shl(Object* a, Object* b, Object** result) {
  if (!native_shift_is_small(b)) return false;
  intptr_t bits = native_smi_value(b);
  intptr_t shifted = static_cast<intptr_t>(native_bits(a) << bits);
  if ((shifted >> bits) != reinterpret_cast<intptr_t>(a)) return false;
  *result = reinterpret_cast<Object*>(shifted);
  return true;
}

inline bool native_shr(Object* a, Object* b, Object** result) {
  if (!native_shift_is_small(b)) return false;
  *result = native_smi(native_smi_value(a) >> native_smi_value(b));
  return true;
}

inline bool native_ushr(Object* a, Object* b, Object** result) {
  if (!native_shift_is_small(b) || native_smi_value(a) < 0) return false;
  *result = native_smi(native_smi_value(a) >> native_smi_value(b));
  return true;
}

// Dividing by -1 can overflow, so that is left to the slow case.
inline bool native_div(Object* a, Object* b, Object** result) {
  intptr_t divisor = native_smi_value(b);
  if (divisor == 0 || divisor == -1) return false;
  *result = native_smi(native_smi_value(a) / divisor);
  return true;
}

inline bool native_mod(Object* a, Object* b, Object** result) {
  intptr_t divisor = native_smi_value(b);
  if (divisor == 0 || divisor == -1) return false;
  *result = native_smi(native_smi_value(a) % divisor);
  return true;
}

// Arrays have their length as a raw word and then the elements.
inline Object** native_array_slot(Object* array, uintptr_t n) {
  if (n >= native_bits(*native_word_address(array, 1))) return nullptr;
  return native_word_address(array, 2 + static_cast<int>(n));
}

inline Object** native_array_element(Object* array, Object* index) {
  if (!native_is_smi(index)) return nullptr;
  return native_array_slot(array, static_cast<uintptr_t>(native_smi_value(index)));
}

// Lists have their backing as the first field and their size as the second.
// The runtime doesn't trust either of them, so we can't do that here either.
// Returns false if the size isn't a smi or if the index is out of range.
inline bool native_list_index(Object* list, Object* index, uintptr_t* n) {
  Object* size = native_field(list, 1);
  if (!native_are_smis(index, size)) return false;
  *n = static_cast<uintptr_t>(native_smi_value(index));
  return *n < static_cast<uintptr_t>(native_smi_value(size));
}

// Returns null if the backing isn't a plain array, or if the index isn't a smi
// that is in range. The container is what the write barrier needs.
inline Object** native_list_element(Object* list, Object* index, Object** container) {
  uintptr_t n = 0;
  if (!native_list_index(list, index, &n)) return nullptr;
  Object* backing = native_field(list, 0);
  if (!native_has_class_tag(backing, NATIVE_ARRAY_TAG)) return nullptr;
  *container = backing;
  return native_array_slot(backing, n);
}

// Big lists have a large array as their backing. It has a vector of arraylets
// as its second field. Very large arrays have more levels, which are left to
// the runtime.
inline Object** native_large_list_element(NativeContext* c, Object* list, Object* index,
                                          Object** container) {
  uintptr_t n = 0;
  if (!native_list_index(list, index, &n)) return nullptr;
  Object* backing = native_field(list, 0);
  if (native_has_class_tag(backing, NATIVE_ARRAY_TAG)) {
    *container = backing;
    return native_array_slot(backing, n);
  }
  if (!native_is_instance(backing) ||
      static_cast<int>(native_heap_class_id(backing)) != c->large_array_class_id) {
    return nullptr;
  }
  Object* vector = native_field(backing, 1);
  if (!native_has_class_tag(vector, NATIVE_ARRAY_TAG)) return nullptr;
  Object** slot = native_array_slot(vector, n / NATIVE_ARRAYLET_SIZE);
  if (slot == nullptr) return nullptr;
  Object* arraylet = *slot;
  if (!native_has_class_tag(arraylet, NATIVE_ARRAY_TAG)) return nullptr;
  *container = arraylet;
  return native_array_slot(arraylet, n % NATIVE_ARRAYLET_SIZE);
}

inline void native_store_element(NativeContext* c, Object* container, Object** element,
                                 Object* value, bool needs_barrier) {
  if (needs_barrier) {
    uintptr_t card = native_bits(container) >> NATIVE_CARD_SIZE_LOG_2;
    *reinterpret_cast<uint8_t*>(card + c->remembered_set_bias) = NATIVE_NEW_SPACE_POINTERS;
  }
  *element = value;
}

inline bool native_array_at(NativeContext* /*c*/, Object* array, Object* index, Object** result) {
  Object** element = native_array_element(array, index);
  if (element == nullptr) return false;
  *result = *element;
  return true;
}

inline bool native_array_at_put(NativeContext* c, Object* array, Object* index, Object* value,
                                 bool needs_barrier) {
  Object** element = native_array_element(array, index);
  if (element == nullptr) return false;
  native_store_element(c, array, element, value, needs_barrier);
  return true;
}

inline bool native_list_at(NativeContext* /*c*/, Object* list, Object* index, Object** result) {
  Object* container = nullptr;
  Object** element = native_list_element(list, index, &container);
  if (element == nullptr) return false;
  *result = *element;
  return true;
}

inline bool native_large_list_at(NativeContext* c, Object* list, Object* index, Object** result) {
  Object* container = nullptr;
  Object** element = native_large_list_element(c, list, index, &container);
  if (element == nullptr) return false;
  *result = *element;
  return true;
}

inline bool native_list_at_put(NativeContext* c, Object* list, Object* index, Object* value,
                                 bool needs_barrier) {
  Object* container = nullptr;
  Object** element = native_list_element(list, index, &container);
  if (element == nullptr) return false;
  native_store_element(c, container, element, value, needs_barrier);
  return true;
}

inline bool native_large_list_at_put(NativeContext* c, Object* list, Object* index, Object* value,
                                 bool needs_barrier) {
  Object* container = nullptr;
  Object** element = native_large_list_element(c, list, index, &container);
  if (element == nullptr) return false;
  native_store_element(c, container, element, value, needs_barrier);
  return true;
}

// Byte arrays have their length as a raw word, which is
// negative if the bytes are somewhere else. Those are left to the runtime.
inline uint8_t* native_byte_element(Object* bytes, Object* index) {
  if (!native_is_smi(index)) return nullptr;
  intptr_t length = reinterpret_cast<intptr_t>(*native_word_address(bytes, 1));
  if (length < 0) return nullptr;
  uintptr_t n = static_cast<uintptr_t>(native_smi_value(index));
  if (n >= static_cast<uintptr_t>(length)) return nullptr;
  return reinterpret_cast<uint8_t*>(native_word_address(bytes, 2)) + n;
}

inline bool native_byte_array_at(NativeContext* /*c*/, Object* bytes, Object* index, Object** result) {
  uint8_t* element = native_byte_element(bytes, index);
  if (element == nullptr) return false;
  *result = native_smi(*element);
  return true;
}

inline bool native_byte_array_at_put(Object* bytes, Object* index, Object* value, Object** result) {
  if (!native_is_smi(value)) return false;
  uint8_t* element = native_byte_element(bytes, index);
  if (element == nullptr) return false;
  uint8_t byte = static_cast<uint8_t>(native_smi_value(value));
  *element = byte;
  *result = native_smi(byte);
  return true;
}

// Reading an integer doesn't involve any calls. Calls are expensive in native
// code, even if they are rarely made, because the compiler saves the return
// address on the hot paths of the functions that make them.
inline int64_t native_int_value(Object* object) {
  if (native_is_smi(object)) return native_smi_value(object);
  int64_t value = 0;
  __builtin_memcpy(&value, native_word_address(object, 1), sizeof(value));
  return value;
}

inline bool native_is_true(NativeContext* c, Object* value) {
  return value != c->false_object && value != c->null_object;
}

// Decides the cases of == that don't need to look at the objects. Returns
// 1 or 0 for the result, and -1 if the slow path has to figure it out.
inline int native_equals(NativeContext* c, Object* a, Object* b) {
  if (native_are_smis(a, b)) return a == b;
  if (a == c->null_object || b == c->null_object) return a == b;
  // The same object is equal to itself, except for NaNs.
  if (a == b && !native_is_smi(a) && !native_is_double(a)) return 1;
  return -1;
}

}  // namespace toit

#endif  // TOIT_NATIVE_ABI_H_
