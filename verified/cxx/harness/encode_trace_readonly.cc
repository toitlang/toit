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

// encode_error's trace encoder is read-only on the heap (the retry rule of
// core.encode_error, CONTRACTS.toml [prim_retry]; the encode-error-body
// job stubs it with this property).
//
// Statement: ProgramOrientedEncoder's constructor and
// ProgramOrientedEncoder::encode_error(Object*, Object*, Stack*), with
// everything they call for the trace (Visitor::accept, EncodeVisitor's
// visit_* methods with visit_elements, skip_collection and is_valid_list,
// Stack::frames_do, v2_frames_do and V2FrameWalker, EncodeFrameCallback,
// the Encoder writers and MallocedBuffer::put_byte), write no heap object
// and no program data (the roots, the class ids, the bytecodes, the
// snapshot UUID): only the native buffer and their own locals (the
// visitor, the walker, the callback). Every property below is named
// "trace_readonly: ...".
//
// The argument is modular, one job per function (CXXV_TRACE_<MODE>): each
// runs the real function on harness objects of arbitrary contents and
// compares every one of them word for word with a snapshot taken before
// the call (oom_clean.h's cxxv::Snapshot; the program field by field;
// objects of arbitrary size: an arbitrary witness word), with ESBMC's
// pointer checks on, so a store anywhere but the native buffer or a local
// is either a changed snapshot or an invalid pointer. The recursion goes
// through Visitor::accept only (visit_elements' sub.accept, the
// constructor's and encode_error's accepts) and visit_task's call of
// visit_instance: in every mode but ACCEPT, accept is the stub below,
// which writes no heap memory (it leaves the native buffer at any later
// fill state), and in TASK visit_instance is a stub. Mode ACCEPT proves
// accept's own dispatch writes nothing given that each visit_* method
// writes nothing, and the other modes prove each visit_* method (and the
// two entry points) writes nothing given that accept writes nothing. Every
// trace is a finite call tree (the nesting limit stops visit_elements at
// level 16, every loop is bounded), so by induction on its height no call
// of the trace writes a heap object or the program.
//
// Modes:
//   ACCEPT      Visitor::accept on a smi or an object of any header (every
//               class tag; the others end in FATAL), visit_* stubbed.
//   SCALAR      visit_smi, visit_double, visit_large_integer, visit_oddball
//               (the program's null, true and false roots).
//   STRING      visit_string, internal (up to 256 bytes stored: every path
//               of the 255-byte prefix cut) or external content of any
//               length.
//   BYTE_ARRAY  visit_byte_array (Encoder::write_byte_array): internal (up
//               to 40 bytes stored: the encoded prefix), external raw
//               bytes of any length, external proxy.
//   ARRAY       visit_array (skip_collection, visit_elements) at every
//               level up to the limit, any length.
//   INSTANCE    visit_instance: a list (its fields any references of the
//               heap: a valid list with its backing, an invalid one), any
//               other instance, at every level.
//   TASK        visit_task (its visit_instance a stub, INSTANCE's).
//   STACK       visit_stack of a format-2 stack (the untrusted programs'
//               format: src/primitive_programs_registry.cc refuses a
//               format-1 program for an untrusted policy) of at most 3
//               frame records, any skip count, any bytecodes (4 to 8):
//               both frames_do walks with the callback, whole (the walk's
//               loop unwound for those 3 frames: --unwindsetname).
//   FRAME_STEP  one iteration of v2_frames_do's loop (V2FrameWalker::next
//               and EncodeFrameCallback::do_frame) at any cursor of a stack
//               of any number of frames, any bytecodes: with STACK, the
//               loop for any number of frames (its control writes only the
//               walker).
//   FORMAT1     frames_do of a format-1 program (reachable from trusted
//               processes only), a stack of 3 slots, each a frame marker
//               or a bytecode pointer (the interpreter's stacks).
//   ERROR_BODY  ProgramOrientedEncoder's constructor (the program's SDK
//               version root, the VM model string, the snapshot UUID) and
//               encode_error's body, the accepts stubbed.
//
// Bounds of the model (sizes of harness storage that cover every path of
// the code, not restrictions of the property, except where said): strings
// beyond 256 bytes and byte arrays beyond 40 bytes take the same paths
// (the code reads at most their first 256 or 40 bytes); collections read
// at most 10 elements; STACK's 3 frames are a bounded case whose loop body
// FRAME_STEP covers for any number of frames; FORMAT1's 3 slots bound the
// format-1 walk (not reachable from untrusted processes); instance fields
// and the native buffer state are any of the model's (a smi or a heap
// object of the harness; any fill state). The visit_* modes set the
// encoder's two fields directly (ERROR_BODY runs its constructor).

#include "prelude.h"
#ifdef CXXV_ESP32_CONFIG
// The ESP32 configuration (ILP32-esp32): the devices' TOIT_FREERTOS
// constants (the 40-frame trace cap of src/encoder.cc).
#include "device_esp32.h"
#endif
#define private public
#define protected public
#include "objects_inline.h"
#include "encoder.h"
#include "visitor.h"
#include "heap.h"
#include "bytecodes.h"
#include "profiler.h"
#include "utils.h"
#include "uuid.h"
#include "encoder.cc"
#if defined(CXXV_TRACE_ACCEPT)
#include "visitor.cc"
#endif
#if defined(CXXV_TRACE_STACK) || defined(CXXV_TRACE_FRAME_STEP) || defined(CXXV_TRACE_FORMAT1)
#include "objects.cc"
#endif
#undef protected
#undef private
#include "oom_clean.h"

#define CXXV_READONLY(condition, what) CXXV_ASSERT((condition), "trace_readonly: " what)

using namespace toit;

extern Program image;

// A byte-wise snapshot (unrolled at compile time, like cxxv::Snapshot):
// for the program, whose fields are not all words (ESBMC rejects a word
// read across its smaller fields as a misaligned field access).
template<size_t N>
struct Bytes {
  static void copy(uint8* to, const uint8* from) {
    Bytes<N / 2>::copy(to, from);
    Bytes<N - N / 2>::copy(to + N / 2, from + N / 2);
  }
  static bool same(const uint8* a, const uint8* b) {
    return Bytes<N / 2>::same(a, b) && Bytes<N - N / 2>::same(a + N / 2, b + N / 2);
  }
};
template<>
struct Bytes<1> {
  static void copy(uint8* to, const uint8* from) { to[0] = from[0]; }
  static bool same(const uint8* a, const uint8* b) { return a[0] == b[0]; }
};

template<size_t N>
class ByteSnapshot {
 public:
  explicit ByteSnapshot(const void* object) : object_(static_cast<const uint8*>(object)) {
    Bytes<N>::copy(copy_, object_);
  }
  bool same() const { return Bytes<N>::same(copy_, object_); }

 private:
  const uint8* object_;
  uint8 copy_[N];
};
// An array of ints (the program's offset and entry tables).
template<size_t N>
struct Ints {
  static void copy(int* to, const int* from) { Ints<N - 1>::copy(to, from); to[N - 1] = from[N - 1]; }
  static bool same(const int* a, const int* b) { return a[N - 1] == b[N - 1] && Ints<N - 1>::same(a, b); }
};
template<>
struct Ints<0> {
  static void copy(int*, const int*) {}
  static bool same(const int*, const int*) { return true; }
};

// The whole program, field by field, each read at its own type (ESBMC
// rejects a word read across smaller fields as a misaligned field access):
// the flash header and the snapshot UUID byte by byte, the tables' and
// lists' pointers and lengths, the words, the int tables, the raw heap's
// block list, the roots and the builtin class ids word by word.
class ProgramSnapshot {
  static const size_t INVOKES = sizeof(Program::invoke_bytecode_offsets_) / sizeof(int);
  static const size_t ENTRIES = sizeof(Program::entry_point_indexes_) / sizeof(int);

 public:
  explicit ProgramSnapshot(const Program* p)
      : p_(p), header_(&p->header_), uuid_(p->snapshot_uuid_), heap_(&p->heap_), roots_(p->roots_),
        ids_(p->_builtin_class_ids),
        globals_(p->global_variables.array_), globals_length_(p->global_variables.length_),
        literals_(p->literals.array_), literals_length_(p->literals.length_),
        dispatch_(p->dispatch_table), check_ids_(p->class_check_ids), check_offsets_(p->interface_check_offsets),
        class_bits_(p->class_bits), bytecodes_(p->bytecodes), height_(p->global_max_stack_height_) {
    Ints<INVOKES>::copy(invokes_, p->invoke_bytecode_offsets_);
    Ints<ENTRIES>::copy(entries_, p->entry_point_indexes_);
  }

  bool same() const {
    return header_.same() && uuid_.same() && heap_.same() && roots_.same() && ids_.same() &&
           globals_ == p_->global_variables.array_ && globals_length_ == p_->global_variables.length_ &&
           literals_ == p_->literals.array_ && literals_length_ == p_->literals.length_ &&
           same_list(dispatch_, p_->dispatch_table) && same_list(check_ids_, p_->class_check_ids) &&
           same_list(check_offsets_, p_->interface_check_offsets) && same_list(class_bits_, p_->class_bits) &&
           same_list(bytecodes_, p_->bytecodes) && height_ == p_->global_max_stack_height_ &&
           Ints<INVOKES>::same(invokes_, p_->invoke_bytecode_offsets_) &&
           Ints<ENTRIES>::same(entries_, p_->entry_point_indexes_);
  }

 private:
  template<typename T>
  static bool same_list(const List<T>& a, const List<T>& b) { return a.data_ == b.data_ && a.length_ == b.length_; }

  const Program* p_;
  ByteSnapshot<sizeof(Program::header_)> header_;
  ByteSnapshot<UUID_SIZE> uuid_;
  cxxv::Snapshot<sizeof(Program::heap_)> heap_;
  cxxv::Snapshot<sizeof(Program::roots_)> roots_;
  cxxv::Snapshot<sizeof(Program::_builtin_class_ids)> ids_;
  Object** globals_;
  int globals_length_;
  Object** literals_;
  int literals_length_;
  List<int32> dispatch_;
  List<uint16> check_ids_, check_offsets_, class_bits_;
  List<uint8> bytecodes_;
  word height_;
  int invokes_[INVOKES];
  int entries_[ENTRIES];
};
// Every field of Program is compared above: the listed fields and at most
// the padding after the two int tables.
static_assert(sizeof(Program) - (sizeof(Program::header_) + 2 * sizeof(Program::Table<Object*>) +
                                 sizeof(List<int32>) + 4 * sizeof(List<uint8>) + UUID_SIZE + sizeof(word) +
                                 sizeof(Program::invoke_bytecode_offsets_) + sizeof(Program::heap_) +
                                 sizeof(Program::roots_) + sizeof(Program::_builtin_class_ids) +
                                 sizeof(Program::entry_point_indexes_)) <= 2 * sizeof(int),
              "the program snapshot covers every field");

void toit::fail(const char*, ...) { abort(); }

#if !defined(CXXV_TRACE_STACK) && !defined(CXXV_TRACE_FRAME_STEP) && !defined(CXXV_TRACE_FORMAT1)
// The definition of src/utils.cc.
const char* toit::vm_sdk_model() { return TOIT_MODEL; }
#endif

#if !defined(CXXV_TRACE_ACCEPT)
// The induction hypothesis: a nested accept writes no heap object. It may
// write the native buffer: it leaves it at any later fill state (the
// visitors never read the buffer's content, only has_overflow()).
static unsigned accepted;
void Visitor::accept(Object*) {
  ++accepted;
  auto* buffer = static_cast<MallocedBuffer*>(static_cast<EncodeVisitor*>(this)->encoder_->buffer());
  word position = nondet_word();
  CXXV_ASSUME(position >= buffer->pos_);
  buffer->pos_ = position;
}
#endif

// The visitor of the modes: EncodeVisitor itself, with visit_stack
// overridden in the class by a call of EncodeVisitor's. ESBMC 8.6 makes no
// usable virtual table for EncodeVisitor, whose visit_stack is defined
// outside the class (every virtual call on it is an invalid pointer
// dereference; CXX-VERIFICATION-PILOT.md T6, the virtual-table side of
// T4); a class whose virtual methods are all defined in it is dispatched
// correctly. The override only forwards: the dispatch reaches the same
// code.
class TraceVisitor : public EncodeVisitor {
 public:
  explicit TraceVisitor(ProgramOrientedEncoder* encoder) : EncodeVisitor(encoder) {}
  TraceVisitor(ProgramOrientedEncoder* encoder, int level) : EncodeVisitor(encoder, level) {}
  void visit_stack(Stack* stack) override { EncodeVisitor::visit_stack(stack); }
};

// Arbitrary contents for a word array (unrolled at compile time: no loop,
// so the job's unwinding bound is that of the code under test).
template<size_t N>
struct Fill {
  static void arbitrary(uword* words) { Fill<N - 1>::arbitrary(words); words[N - 1] = nondet_ulong(); }
};
template<>
struct Fill<0> {
  static void arbitrary(uword*) {}
};
template<size_t N>
static void arbitrary(uword (&words)[N]) { Fill<N>::arbitrary(words); }

// An object of the harness: an untagged word array of static storage.
template<size_t N>
static HeapObject* object_at(uword (&words)[N]) {
  return HeapObject::from_address(reinterpret_cast<uword>(words));
}

// A header word: class id and tag as HeapObject::_set_header writes them.
static uword header_word(uword class_id, unsigned tag) {
  return reinterpret_cast<uword>(Smi::from((class_id << HeapObject::CLASS_ID_OFFSET) | tag));
}

// The native buffer at any fill state (pos_ arbitrary: a counting pass
// past its end included).
static MallocedBuffer* native_buffer() {
  auto* buffer = new MallocedBuffer(8);
  CXXV_ASSUME(buffer != nullptr && buffer->has_content());
  word position = nondet_word();
  CXXV_ASSUME(position >= 0);
  buffer->pos_ = position;
  return buffer;
}

// The encoder of the visit_* modes: its two fields set without the
// constructor (whose UUID loop would raise every mode's unwinding bound to
// 17; mode ERROR_BODY covers the constructor). The class has no virtual
// methods: the fields are all of it.
// Typed storage (a union member): an encoder in raw words made ESBMC
// rebuild its pointers from bytes, against every object.
static_assert(sizeof(ProgramOrientedEncoder) == 2 * sizeof(word), "the encoder is its buffer and its program");
union EncoderStorage {
  EncoderStorage() {}
  ProgramOrientedEncoder encoder;
};
static EncoderStorage encoder_storage;
static ProgramOrientedEncoder* trace_encoder(Buffer* buffer) {
  ProgramOrientedEncoder* encoder = &encoder_storage.encoder;
  encoder->buffer_ = buffer;
  encoder->program_ = &image;
  return encoder;
}

#if defined(CXXV_TRACE_ACCEPT)

static unsigned visits;
class StubVisitor : public Visitor {
  void visit_smi(Smi*) override { ++visits; }
  void visit_string(String*) override { ++visits; }
  void visit_array(Array*) override { ++visits; }
  void visit_byte_array(ByteArray*) override { ++visits; }
  void visit_stack(Stack*) override { ++visits; }
  void visit_instance(Instance*) override { ++visits; }
  void visit_oddball(HeapObject*) override { ++visits; }
  void visit_double(Double*) override { ++visits; }
  void visit_large_integer(LargeInteger*) override { ++visits; }
  void visit_task(Task*) override { ++visits; }
};

static uword cell[4];

int main() {
  static_assert(WORD_BIT_SIZE == CXXV_WORD_BITS, "target word width");
  arbitrary(cell);
  uword header = nondet_ulong();
  CXXV_ASSUME(is_smi(reinterpret_cast<Object*>(header)));
  cell[0] = header;
  Object* object = nondet_bool() ? static_cast<Object*>(Smi::from(nondet_int())) : object_at(cell);
  cxxv::Snapshot<sizeof(cell)> before(cell);
  StubVisitor visitor;
  visitor.accept(object);
  CXXV_READONLY(before.same(), "accept's dispatch writes no object");
  CXXV_ASSERT(visits == 1, "one visit per accepted object");
}

#elif defined(CXXV_TRACE_SCALAR)

static uword roots[3];
static uword boxed[1 + 8 / sizeof(word)];

int main() {
  static_assert(WORD_BIT_SIZE == CXXV_WORD_BITS, "target word width");
  for (int i = 0; i < 3; i++) roots[i] = header_word(nondet_uint() & HeapObject::CLASS_ID_MASK, ODDBALL_TAG);
  arbitrary(boxed);
  image.set_null_object(HeapObject::from_address(reinterpret_cast<uword>(roots)));
  image.set_true_object(HeapObject::from_address(reinterpret_cast<uword>(roots + 1)));
  image.set_false_object(HeapObject::from_address(reinterpret_cast<uword>(roots + 2)));
  unsigned kind = nondet_uint();
  boxed[0] = header_word(nondet_uint() & HeapObject::CLASS_ID_MASK, kind == 1 ? DOUBLE_TAG : LARGE_INTEGER_TAG);
  MallocedBuffer* buffer = native_buffer();
  ProgramOrientedEncoder& encoder = *trace_encoder(buffer);
  cxxv::Snapshot<sizeof(roots)> roots_before(roots);
  cxxv::Snapshot<sizeof(boxed)> boxed_before(boxed);
  ProgramSnapshot program_before(&image);
  TraceVisitor visitor(&encoder);
  if (kind == 0) {
    word value = nondet_word();
    CXXV_ASSUME(Smi::is_valid(value));
    visitor.visit_smi(Smi::from(value));
  } else if (kind == 1) {
    visitor.visit_double(static_cast<Double*>(object_at(boxed)));
  } else if (kind == 2) {
    visitor.visit_large_integer(static_cast<LargeInteger*>(object_at(boxed)));
  } else {
    unsigned which = nondet_uint();
    CXXV_ASSUME(which < 3);
    visitor.visit_oddball(HeapObject::from_address(reinterpret_cast<uword>(roots + which)));
  }
  CXXV_READONLY(roots_before.same(), "the program's oddball roots are unchanged");
  CXXV_READONLY(boxed_before.same(), "a boxed number is unchanged");
  CXXV_READONLY(program_before.same(), "the program is unchanged");
  delete buffer;
}

#elif defined(CXXV_TRACE_STRING)

// The string's words: the header, the half words, and up to 256 content
// bytes and the terminator (internal), or the external length and address.
static uword words[(String::INTERNAL_HEADER_SIZE + 257 + sizeof(word) - 1) / sizeof(word)];
static uword content[(257 + sizeof(word) - 1) / sizeof(word)];
static_assert(String::EXTERNAL_OBJECT_SIZE <= sizeof(words), "room for the external fields");

int main() {
  static_assert(WORD_BIT_SIZE == CXXV_WORD_BITS, "target word width");
  arbitrary(words);
  arbitrary(content);
  words[0] = header_word(nondet_uint() & HeapObject::CLASS_ID_MASK, STRING_TAG);
  auto* string = static_cast<String*>(object_at(words));
  word length = nondet_word();
  CXXV_ASSUME(length >= 0);
  if (nondet_bool()) {
    CXXV_ASSUME(length <= 256);
    string->_set_length(length);
  } else {
    // External content: any length (the visitor reads at most 256 bytes).
    string->_set_external_length(length);
    string->_set_external_address(reinterpret_cast<uint8*>(content));
  }
  MallocedBuffer* buffer = native_buffer();
  ProgramOrientedEncoder& encoder = *trace_encoder(buffer);
  TraceVisitor visitor(&encoder);
  cxxv::Snapshot<sizeof(words)> before(words);
  cxxv::Snapshot<sizeof(content)> content_before(content);
  visitor.visit_string(string);
  CXXV_READONLY(before.same() && content_before.same(), "the string and its content are unchanged");
  delete buffer;
}

#elif defined(CXXV_TRACE_BYTE_ARRAY)

static uword words[2 + 40 / sizeof(word)];
static uword external[40 / sizeof(word)];

int main() {
  static_assert(WORD_BIT_SIZE == CXXV_WORD_BITS, "target word width");
  arbitrary(words);
  arbitrary(external);
  words[0] = header_word(nondet_uint() & HeapObject::CLASS_ID_MASK, BYTE_ARRAY_TAG);
  word length = nondet_word();
  CXXV_ASSUME(length >= 0);
  bool is_external = nondet_bool();
  word tag = nondet_word();
  bool proxy = is_external && tag != RawByteTag;
  if (is_external) {
    words[1] = static_cast<uword>(-1 - length);
    words[2] = proxy ? nondet_ulong() : reinterpret_cast<uword>(external);
    words[3] = static_cast<uword>(tag);
  } else {
    // In-heap content: the visitor reads at most 40 bytes, stored here.
    CXXV_ASSUME(length <= 40);
    words[1] = static_cast<uword>(length);
  }
  auto* array = static_cast<ByteArray*>(object_at(words));
  MallocedBuffer* buffer = native_buffer();
  ProgramOrientedEncoder& encoder = *trace_encoder(buffer);
  TraceVisitor visitor(&encoder);
  cxxv::Snapshot<sizeof(words)> before(words);
  cxxv::Snapshot<sizeof(external)> external_before(external);
  visitor.visit_byte_array(array);
  CXXV_READONLY(before.same() && external_before.same(), "the byte array and its content are unchanged");
  delete buffer;
}

#elif defined(CXXV_TRACE_ARRAY) || defined(CXXV_TRACE_INSTANCE) || defined(CXXV_TRACE_TASK)

#if defined(CXXV_TRACE_TASK)
// visit_task's callee visit_instance is mode INSTANCE's: here a stub that
// writes nothing and checks that it gets the task.
static Instance* expected_instance;
static unsigned instance_visits;
class TaskVisitor : public TraceVisitor {
 public:
  using TraceVisitor::TraceVisitor;
  void visit_instance(Instance* instance) override {
    CXXV_ASSERT(instance == expected_instance, "visit_task visits the task as an instance");
    ++instance_visits;
  }
};
#endif

static uword backing[2 + 12];
// The instance: a header word and four reference fields, typed (references
// stored as words would be rebuilt from bytes when read: T7).
struct InstanceStorage {
  uword header;
  Object* fields[4];
};
static InstanceStorage instance_words;

int main() {
  static_assert(WORD_BIT_SIZE == CXXV_WORD_BITS, "target word width");
  arbitrary(backing);
  backing[0] = header_word(nondet_uint() & HeapObject::CLASS_ID_MASK, ARRAY_TAG);
  word length = nondet_word();
  CXXV_ASSUME(length >= 0);
  backing[1] = static_cast<uword>(length);
  auto* array = static_cast<Array*>(object_at(backing));
  auto* instance = static_cast<Instance*>(HeapObject::from_address(reinterpret_cast<uword>(&instance_words)));
  // The instance's fields hold references of this heap (Toit code can set
  // a list's fields to anything): each a smi or the array (a backing that
  // is a heap object but not an array is left out: is_valid_list only
  // reads its header; with it the job took more than 150 s).
  // (The array's elements are only handed to accept, the stub.)
  bool list = nondet_bool();
  unsigned tag = nondet_bool() ? INSTANCE_TAG : TASK_TAG;
  // The program's list class id: any id (set before the snapshot).
  uword list_id = nondet_uint() & HeapObject::CLASS_ID_MASK;
  image.set_list_class_id(Smi::from(list_id));
  uword class_id = list ? list_id : nondet_uint();
  instance_words.header = header_word(class_id & HeapObject::CLASS_ID_MASK, tag);
  for (int i = 0; i < 4; i++) {
    word value = nondet_word();
    CXXV_ASSUME(Smi::is_valid(value));
    instance_words.fields[i] = nondet_bool() ? static_cast<Object*>(array) : Smi::from(value);
  }
  MallocedBuffer* buffer = native_buffer();
  ProgramOrientedEncoder& encoder = *trace_encoder(buffer);
  int level = nondet_int();
  CXXV_ASSUME(level >= 0 && level <= 16);
#if defined(CXXV_TRACE_TASK)
  TaskVisitor visitor(&encoder, level);
  expected_instance = instance;
#else
  TraceVisitor visitor(&encoder, level);
#endif
  cxxv::Snapshot<sizeof(backing)> backing_before(backing);
  cxxv::Snapshot<sizeof(instance_words)> instance_before(&instance_words);
  ProgramSnapshot program_before(&image);
#if defined(CXXV_TRACE_ARRAY)
  visitor.visit_array(array);
#elif defined(CXXV_TRACE_INSTANCE)
  visitor.visit_instance(instance);
#else
  visitor.visit_task(reinterpret_cast<Task*>(instance));
  CXXV_ASSERT(instance_visits == 1, "visit_task visits one instance");
#endif
  CXXV_READONLY(backing_before.same() && instance_before.same(), "the array and the instance are unchanged");
  CXXV_READONLY(program_before.same(), "the program is unchanged");
  delete buffer;
}

#elif defined(CXXV_TRACE_STACK)

static const int FRAMES = 3;
static uword stack_words[Stack::HEADER_SIZE / WORD_SIZE + FRAMES * Stack::V2_FRAME_WORDS];
static uword code_words[8 / sizeof(word)];

int main() {
  static_assert(WORD_BIT_SIZE == CXXV_WORD_BITS, "target word width");
  arbitrary(stack_words);
  arbitrary(code_words);
  stack_words[0] = header_word(nondet_uint() & HeapObject::CLASS_ID_MASK, STACK_TAG);
  int frames = nondet_int();
  CXXV_ASSUME(frames >= 0 && frames <= FRAMES);
  stack_words[Stack::TRY_TOP_OFFSET / WORD_SIZE] = static_cast<uword>(frames * Stack::V2_FRAME_WORDS);
  auto* stack = static_cast<Stack*>(object_at(stack_words));
  uint8* code = reinterpret_cast<uint8*>(code_words);
  code[0] = 'T';
  code[1] = 'B';
  code[2] = 'C';
  code[3] = '3';
  int length = nondet_int();
  CXXV_ASSUME(length >= 4 && length <= 8);
  image.bytecodes = List<uint8>(code, length);
  Stack::v2_frames_skip_ = nondet_int();
  MallocedBuffer* buffer = native_buffer();
  ProgramOrientedEncoder& encoder = *trace_encoder(buffer);
  TraceVisitor visitor(&encoder);
  cxxv::Snapshot<sizeof(stack_words)> stack_before(stack_words);
  cxxv::Snapshot<sizeof(code_words)> code_before(code_words);
  ProgramSnapshot program_before(&image);
  visitor.visit_stack(stack);
  CXXV_READONLY(stack_before.same(), "the stack is unchanged");
  CXXV_READONLY(code_before.same() && program_before.same(), "the program and its bytecodes are unchanged");
  delete buffer;
}

#elif defined(CXXV_TRACE_FRAME_STEP)

int main() {
  static_assert(WORD_BIT_SIZE == CXXV_WORD_BITS, "target word width");
  int frames = nondet_int();
  CXXV_ASSUME(0 <= frames && frames <= (Stack::V2_MAX_LENGTH - 1) / Stack::V2_FRAME_WORDS);
  word total = Stack::HEADER_SIZE / WORD_SIZE + frames * Stack::V2_FRAME_WORDS;
  auto* words = static_cast<uword*>(malloc(total * sizeof(word)));
  CXXV_ASSUME(words != nullptr);
  words[0] = header_word(nondet_uint() & HeapObject::CLASS_ID_MASK, STACK_TAG);
  words[Stack::TRY_TOP_OFFSET / WORD_SIZE] = static_cast<uword>(frames * Stack::V2_FRAME_WORDS);
  words[Stack::PENDING_STACK_CHECK_METHOD_OFFSET / WORD_SIZE] = static_cast<uword>(nondet_int());
  auto* stack = static_cast<Stack*>(HeapObject::from_address(reinterpret_cast<uword>(words)));
  int length = nondet_int();
  CXXV_ASSUME(length >= 0 && length < V2_MAX_BYTECODES);
  uint8* code = static_cast<uint8*>(malloc(length));
  CXXV_ASSUME(length == 0 || code != nullptr);
  image.bytecodes = List<uint8>(code, length);
  // Any word of the stack and any byte of the bytecodes, before the step.
  word witness = nondet_word();
  CXXV_ASSUME(witness >= 0 && witness < total);
  uword witness_value = words[witness];
  int code_witness = nondet_int();
  CXXV_ASSUME(length == 0 || (code_witness >= 0 && code_witness < length));
  uint8 code_value = length > 0 ? code[code_witness] : 0;
  ProgramSnapshot program_before(&image);

  int skip = nondet_int();
  V2FrameWalker walker(stack, skip);
  int index = nondet_int();
  CXXV_ASSUME(index >= 0 && index <= walker.count());
  walker.next_ = index;
  MallocedBuffer* buffer = native_buffer();
  Encoder encoder(buffer);
  int number_of_frames = nondet_int();
  CXXV_ASSUME(number_of_frames >= 0);
  EncodeFrameCallback callback(&encoder, number_of_frames);
  // The frames written so far: at most the frames visited so far.
  int written = nondet_int();
  CXXV_ASSUME(written >= 0 && written <= index);
  callback.count_ = written;
  walker.next(&image, &callback);
  CXXV_READONLY(words[witness] == witness_value, "every stack word is unchanged");
  CXXV_READONLY(length == 0 || code[code_witness] == code_value, "every bytecode is unchanged");
  CXXV_READONLY(program_before.same(), "the program is unchanged");
  delete buffer;
  free(code);
  free(words);
}

#elif defined(CXXV_TRACE_FORMAT1)

static const int SLOTS = 3;
static uword stack_words[Stack::HEADER_SIZE / WORD_SIZE + SLOTS];
static uword code_words[8 / sizeof(word)];

int main() {
  static_assert(WORD_BIT_SIZE == CXXV_WORD_BITS, "target word width");
  arbitrary(stack_words);
  arbitrary(code_words);
  stack_words[0] = header_word(nondet_uint() & HeapObject::CLASS_ID_MASK, STACK_TAG);
  word top = nondet_word();
  CXXV_ASSUME(top >= 0 && top <= SLOTS);
  stack_words[Stack::LENGTH_OFFSET / WORD_SIZE] = SLOTS;
  stack_words[Stack::TOP_OFFSET / WORD_SIZE] = static_cast<uword>(top);
  auto* stack = static_cast<Stack*>(object_at(stack_words));
  uint8* code = reinterpret_cast<uint8*>(code_words);
  int length = nondet_int();
  CXXV_ASSUME(length >= 0 && length <= 8);
  image.bytecodes = List<uint8>(code, length);
  CXXV_ASSUME(!image.is_format2());
  // Each slot is a frame marker or a bytecode pointer (the interpreter's
  // stacks hold a return bcp after each marker; frames_do subtracts it
  // from the bytecodes' start, defined only within them).
  for (int i = 0; i < SLOTS; i++) {
    int offset = nondet_int();
    CXXV_ASSUME(offset >= 0 && offset <= length);
    stack_words[Stack::HEADER_SIZE / WORD_SIZE + i] = nondet_bool()
        ? reinterpret_cast<uword>(image.frame_marker())
        : reinterpret_cast<uword>(code + offset);
  }
  MallocedBuffer* buffer = native_buffer();
  ProgramOrientedEncoder& encoder = *trace_encoder(buffer);
  TraceVisitor visitor(&encoder);
  cxxv::Snapshot<sizeof(stack_words)> stack_before(stack_words);
  cxxv::Snapshot<sizeof(code_words)> code_before(code_words);
  ProgramSnapshot program_before(&image);
  visitor.visit_stack(stack);
  CXXV_READONLY(stack_before.same(), "the stack is unchanged");
  CXXV_READONLY(code_before.same() && program_before.same(), "the program and its bytecodes are unchanged");
  delete buffer;
}

#elif defined(CXXV_TRACE_ERROR_BODY)

static uword args[3];

int main() {
  static_assert(WORD_BIT_SIZE == CXXV_WORD_BITS, "target word width");
  arbitrary(args);
  MallocedBuffer* buffer = native_buffer();
  cxxv::Snapshot<sizeof(args)> args_before(args);
  ProgramSnapshot program_before(&image);
  ProgramOrientedEncoder encoder(&image, buffer);
  CXXV_ASSERT(accepted == 1, "the constructor accepts the SDK version root");
  encoder.encode_error(reinterpret_cast<Object*>(args[0]), reinterpret_cast<Object*>(args[1]),
                       reinterpret_cast<Stack*>(args[2]));
  CXXV_ASSERT(accepted == 4, "encode_error accepts its type, message and stack");
  CXXV_READONLY(args_before.same(), "the arguments are unchanged");
  CXXV_READONLY(program_before.same(), "the program (its roots and snapshot UUID) is unchanged");
  delete buffer;
}

#else
#error "select a mode: -DCXXV_TRACE_<MODE>"
#endif
