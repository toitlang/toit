// Copyright (C) 2026 Toit contributors.

#include "prelude.h"
static void* buffer_malloc(size_t);
static void buffer_free(void*);
#define malloc buffer_malloc
#define free buffer_free
#define private public
#include "encoder.h"
#undef free
#undef malloc
#include "objects_inline.h"
#include "scheduler.h"
#include "process.h"
#undef private

using std::fpclassify;  // Used unqualified by an unrelated primitive in this translation unit.
static void* result_copy(void*, const void*, size_t);
#define memcpy result_copy
#include "primitive_core.cc"
#undef memcpy
#include "oom_clean.h"
#include "card_clause.h"

// The retry rule (oom_clean.h, CONTRACTS.toml [prim_retry]): an
// out-of-memory result (the native buffer's or the result's allocation
// failed: MALLOC_FAILED, ALLOCATION_FAILED) leaves the state as it was: the
// caller process, the current task and its stack unchanged, the native
// buffer released, the argument slots preserved. The task's stack is the
// one store_stack saves the interpreter into (a format-1 program; for
// format 2, the untrusted programs' format, store_stack and load_stack do
// nothing: src/interpreter.cc). The callees are contracts: the trace
// encoder (ProgramOrientedEncoder's constructor and encode_error,
// EncodeVisitor, Stack::frames_do) writes only its native buffer, no heap
// object and no program data (proved by the jobs encode-trace-*,
// encode_trace_readonly.cc, both widths); allocate_byte_array is the
// allocator's contract.

using namespace toit;

// A defined object of static storage (its constructor has no body in this
// unit, so the fields the harness does not set are zero), not an extern one
// of arbitrary contents, which the snapshot below costs ESBMC 8.6 gigabytes
// for and reads inconsistently (verified/CXX-VERIFICATION-PILOT.md, T5).
Process caller(static_cast<ProcessRunner*>(nullptr), nullptr, nullptr);
extern Program image;
extern SchedulerThread thread;
static Object* args[2];
static uword task_words[2];
static uword stack_header = 2 * STACK_TAG;
static Stack* saved_stack;
static unsigned phase;
static word produced;
static word witness;
static uint8 value;
static bool failed_allocation;
static uint8* source;
static unsigned buffer_requests;
static bool buffer_allocated;
static unsigned releases;
static uint8* destination;
static ByteArray* result_array;
static void* array_storage;
static void* external_storage;

static void* buffer_malloc(size_t size) {
  CXXV_ASSERT(phase == 0 && size == STACK_ENCODING_BUFFER_SIZE, "request the configured native buffer first");
  ++buffer_requests;
  source = static_cast<uint8*>(malloc(size));
  buffer_allocated = source != nullptr;
  return source;
}

static void buffer_free(void* ptr) {
  CXXV_ASSERT(ptr == source, "release the original native allocation");
  ++releases;
  free(ptr);
  source = nullptr;
}

ProgramOrientedEncoder::ProgramOrientedEncoder(Program* p, Buffer* b) : Encoder(b), program_(p) {
  auto* out = static_cast<MallocedBuffer*>(b);
  CXXV_ASSERT(phase == 0 && p == &image && out->has_content() &&
              out->content() == source && out->length_ == STACK_ENCODING_BUFFER_SIZE && out->size() == 0,
              "start the encoder only with a live buffer of the configured capacity");
  ++phase;
}

void Interpreter::store_stack(Object** sp, Method pending) {
  CXXV_ASSERT(phase == 1 && this == thread.interpreter() && sp == nullptr && !pending.is_valid(),
              "store the calling interpreter stack before encoding");
  task_words[1] = reinterpret_cast<uword>(saved_stack);
  ++phase;
}

bool ProgramOrientedEncoder::encode_error(Object* type, Object* message, Stack* stack) {
  CXXV_ASSERT(phase == 2 && type == args[1] && message == args[0] && stack == saved_stack,
              "encode the two arguments in order with the newly stored stack");
  auto* out = static_cast<MallocedBuffer*>(buffer());
  out->pos_ = produced;
  if (witness < produced && witness < out->length_) source[witness] = value;
  ++phase;
  return !out->has_overflow();
}

Object** Interpreter::load_stack(Method* pending) {
  CXXV_ASSERT(phase == 3 && this == thread.interpreter() && pending == nullptr,
              "reload the same interpreter stack on either encoding outcome");
  ++phase;
  return nullptr;
}

ByteArray* Process::allocate_byte_array(word length, bool force_external) {
  CXXV_ASSERT(phase == 4 && this == &caller && length == produced &&
              length < STACK_ENCODING_BUFFER_SIZE && !force_external,
              "request exactly the encoded byte count after a successful traversal and reload");
  ++phase;
  if (failed_allocation) return nullptr;
  bool external = nondet_bool();
  array_storage = malloc(external ? 4 * sizeof(word) : 2 * sizeof(word) + length);
  CXXV_ASSUME(array_storage != nullptr);
  auto* words = static_cast<uword*>(array_storage);
  words[0] = 2 * BYTE_ARRAY_TAG;
  words[1] = external ? static_cast<uword>(-1 - length) : static_cast<uword>(length);
  if (external) {
    external_storage = malloc(length == 0 ? 1 : length);
    CXXV_ASSUME(external_storage != nullptr);
    words[2] = reinterpret_cast<uword>(external_storage);
    words[3] = RawByteTag;
  }
  destination = external ? static_cast<uint8*>(external_storage) : reinterpret_cast<uint8*>(words + 2);
  result_array = static_cast<ByteArray*>(HeapObject::from_address(reinterpret_cast<uword>(words)));
  return result_array;
}

// Observe memcpy's contract at an arbitrary byte of its nonoverlapping ranges.
static void* result_copy(void* dst, const void* src, size_t length) {
  CXXV_ASSERT(phase == 5 && dst == destination && src == source && length == static_cast<size_t>(produced),
              "copy from the native buffer into the actual result payload at its exact size");
  ++phase;
  if (witness < produced) static_cast<uint8*>(dst)[witness] = static_cast<const uint8*>(src)[witness];
  return dst;
}

int main() {
  static_assert(WORD_BIT_SIZE == CXXV_WORD_BITS, "target word width");
  caller.program_ = &image;
  caller.scheduler_thread_ = &thread;
  task_words[0] = 2 * TASK_TAG;
  caller.object_heap()->task_ = static_cast<Task*>(HeapObject::from_address(reinterpret_cast<uword>(task_words)));
  saved_stack = static_cast<Stack*>(HeapObject::from_address(reinterpret_cast<uword>(&stack_header)));
  produced = nondet_word();
  witness = nondet_word();
  CXXV_ASSUME(produced >= 0 && witness >= 0);
  value = nondet_uchar();
  failed_allocation = nondet_bool();
  args[0] = reinterpret_cast<Object*>(nondet_ulong());
  args[1] = reinterpret_cast<Object*>(nondet_ulong());
  // The read-only clause: either argument can be a program-heap object (the
  // message a string literal of the image, say). The body hands both to
  // the trace encoder only (its traversal reads, writes no heap object:
  // the encode-trace-* jobs, encode_trace_readonly.cc).
  static uword image_object[4];
  image_object[0] = nondet_ulong() & ~uword{1};
  image_object[1] = nondet_ulong();
  image_object[2] = nondet_ulong();
  image_object[3] = nondet_ulong();
  if (nondet_bool()) args[nondet_bool() ? 0 : 1] = HeapObject::from_address(reinterpret_cast<uword>(image_object));
#ifdef CXXV_RO_MUTANT
  // The read-only mutant (run.sh ro-kept-encode-error) writes its message
  // argument: here always the program-heap object.
  args[0] = HeapObject::from_address(reinterpret_cast<uword>(image_object));
#endif
  cxxv::Snapshot<sizeof(image_object)> image_before(image_object);
  Object* frame[] = {args[0], args[1]};
  task_words[1] = reinterpret_cast<uword>(saved_stack);
  cxxv::Snapshot<sizeof(Process)> caller_before(&caller);
  cxxv::Snapshot<sizeof(task_words)> task_before(task_words);
  cxxv::Snapshot<sizeof(stack_header)> stack_before(&stack_header);
  Object* result = primitive_encode_error(&caller, frame + 1);
  if (cxxv::is_oom_result(result)) {
    CXXV_OOM_CLEAN(caller_before.same(), "the caller process is unchanged");
    CXXV_OOM_CLEAN(task_before.same() && stack_before.same(), "the current task and its stack are unchanged");
    CXXV_OOM_CLEAN(releases == buffer_requests, "the native buffer is released");
    CXXV_OOM_CLEAN(frame[0] == args[0] && frame[1] == args[1], "the argument slots are unchanged");
  }
  int error = -1;
  unsigned expected_phase = 6;
  if (!buffer_allocated) {
    error = Program::MALLOC_FAILED_INDEX;
    expected_phase = 0;
  } else if (produced >= STACK_ENCODING_BUFFER_SIZE) {
    error = Program::OUT_OF_BOUNDS_INDEX;
    expected_phase = 4;
  } else if (failed_allocation) {
    error = Program::ALLOCATION_FAILED_INDEX;
    expected_phase = 5;
  }
  Object* expected = error < 0 ? static_cast<Object*>(result_array) :
      reinterpret_cast<Object*>((static_cast<uword>(error) << Error::ERROR_SHIFT) | Error::ERROR_TAG);
  CXXV_ASSERT(buffer_requests == 1 && releases == 1, "one native buffer request and destructor on every return");
  CXXV_ASSERT(phase == expected_phase && result == expected, "exact result and call sequence on all four outcomes");
  CXXV_ASSERT(frame[0] == args[0] && frame[1] == args[1], "preserve the argument frame");
  CXXV_RO_KEPT(image_before.same(), "a program-heap argument is unchanged");
  // The card clause (card_clause.h; for the generational collector): an
  // object of the heap before the call keeps its words or holds no reference
  // (a byte array); the job gives no card table, so a card byte the
  // primitive wrote would be a pointer violation (none is cleared).
  CXXV_CARD(image_before.same() && task_before.same() && stack_before.same(), "the arguments, the current task and its stack keep their words");
  if (error < 0 && witness < produced) CXXV_ASSERT(destination[witness] == value, "every result byte matches the encoding");
  free(external_storage);
  free(array_storage);
}
