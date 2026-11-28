// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

// The inter-process decoder against messages the encoder can't produce.
//
// A message is a header (the length of the encoding, the number of
// out-of-line blocks), the table of the blocks and the encoding
// (src/messaging.h). The decoder checks every read against the length,
// every out-of-line tag against the table, every block length, and that a
// successful decode took every block; MessageDecoder::deallocate frees the
// blocks of the table without reading the encoding. Before the format had
// a header, the decoder read an inter-process message without a bound
// (its size was INT_MAX) and trusted the pointers and lengths in the
// encoding (the VeriFast proof's assumptions ipc_room, ipc_pointer,
// ipc_external, ipc_length and ipc_end): a truncated encoding was read past
// the buffer, and a message with a block left over leaked it.
//
// Every case is decoded by the main_arguments primitive (as
// task_receive_message: a malformed message is dropped and freed in full)
// and by the external handlers' decoder (no process). The blocks are large
// (mapped by malloc, so mallinfo2 sees a leak) or small (a double free is
// caught by glibc or ASan). A deterministic stream of random encodings
// without blocks runs last.

#include <stdlib.h>
#include <string.h>
#ifdef __GLIBC__
#include <malloc.h>
#endif

#include "../../src/top.h"
#include "../../src/compiler/compiler.h"
#include "../../src/flags.h"
#include "../../src/flash_registry.h"
#include "../../src/heap.h"
#include "../../src/messaging.h"
#include "../../src/objects_inline.h"
#include "../../src/os.h"
#include "../../src/primitive.h"
#include "../../src/process.h"
#include "../../src/process_group.h"
#include "../../src/scheduler.h"
#include "../../src/snapshot.h"
#include "../../src/vm.h"

namespace toit {

// The tags of src/messaging.cc.
static const uint8 TAG_POSITIVE_SMI = 1;
static const uint8 TAG_ARRAY = 6;
static const uint8 TAG_STRING = 10;
static const uint8 TAG_BYTE_ARRAY = 12;
static const uint8 TAG_BYTE_ARRAY_INLINE = 13;

static const word LARGE = 1 << 20;

static size_t mapped_bytes() {
#ifdef __GLIBC__
  return mallinfo2().hblkhd;
#else
  return 0;
#endif
}

static uint8* new_block(word size) {
  uint8* block = unvoid_cast<uint8*>(malloc(size));
  if (block == null) FATAL("malloc failed");
  memset(block, 0x55, size);
  return block;
}

// A message, field by field: the header can disagree with the table and
// the encoding.
class Forged {
 public:
  void byte(uint8 value) {
    if (length_ == CAPACITY) FATAL("encoding too long");
    encoding_[length_++] = value;
  }

  void cardinal(uword value) {
    while (value >= 128) {
      byte(static_cast<uint8>(value % 128 + 128));
      value >>= 7;
    }
    byte(static_cast<uint8>(value));
  }

  void block(uint8* data, uint32 length) {
    if (blocks_ == MAX_BLOCKS) FATAL("too many blocks");
    data_[blocks_] = data;
    lengths_[blocks_] = length;
    blocks_++;
  }

  // The header's fields when they are not the actual ones.
  void set_header(uint32 size, uint32 count) {
    header_size_ = size;
    header_count_ = count;
    forged_ = true;
  }

  // The message, in a new malloced buffer (its table lists the blocks
  // given, even when the header claims another count).
  uint8* build() const {
    word offset = MESSAGING_HEADER_SIZE + blocks_ * (sizeof(uint8*) + sizeof(uint32));
    uint8* result = unvoid_cast<uint8*>(malloc(offset + length_));
    if (result == null) FATAL("malloc failed");
    uint32 header[2] = { static_cast<uint32>(length_), blocks_ };
    if (forged_) {
      header[0] = header_size_;
      header[1] = header_count_;
    }
    memcpy(result, header, sizeof(header));
    memcpy(result + MESSAGING_HEADER_SIZE, data_, blocks_ * sizeof(uint8*));
    memcpy(result + MESSAGING_HEADER_SIZE + blocks_ * sizeof(uint8*), lengths_, blocks_ * sizeof(uint32));
    memcpy(result + offset, encoding_, length_);
    return result;
  }

 private:
  static const int CAPACITY = 4096;
  static const unsigned MAX_BLOCKS = 16;
  uint8 encoding_[CAPACITY];
  word length_ = 0;
  unsigned blocks_ = 0;
  uint8* data_[MAX_BLOCKS];
  uint32 lengths_[MAX_BLOCKS];
  bool forged_ = false;
  uint32 header_size_ = 0;
  uint32 header_count_ = 0;
};

typedef Object* (*PrimitiveFunction)(Process* process, Object** args);

#define CORE_INDEX(name, arity) CORE_##name,
enum { MODULE_CORE(CORE_INDEX) };
#undef CORE_INDEX

static PrimitiveFunction main_arguments_primitive() {
  const PrimitiveEntry* entry = Primitive::at(0, CORE_main_arguments);
  if (entry == null) FATAL("no main_arguments primitive");
  return reinterpret_cast<PrimitiveFunction>(entry->function);
}

static Process* new_process(Program* program, ProcessGroup* group) {
  InitialMemoryManager manager;
  if (!manager.allocate()) FATAL("no memory");
  manager.global_variables = program->global_variables.copy();
  return _new Process(program, group, null, &manager);
}

static void delete_process(ProcessGroup* group, Process* process) {
  group->begin_process_teardown(process);
  delete process;
  group->finish_process_teardown();
}

enum Outcome { DECODED, REFUSED };

// Decodes [message] as main arguments; the process is deleted afterwards
// (the decoded objects' finalizers free their blocks).
static Outcome decode_for_process(Program* program, ProcessGroup* group, const Forged& message, const char* name) {
  size_t before = mapped_bytes();
  Process* process = new_process(program, group);
  process->set_main_arguments(message.build());
  Object* args[1] = { null };
  Object* result = main_arguments_primitive()(process, &args[0]);
  bool refused = Primitive::is_error(result);
  if (refused && process->main_arguments() != null) FATAL("%s: a malformed message was kept", name);
  delete_process(group, process);
  if (mapped_bytes() > before) FATAL("%s: %zu bytes leaked", name, mapped_bytes() - before);
  return refused ? REFUSED : DECODED;
}

// Decodes [message] as the external handlers do (ExternalSystemMessageHandler::run).
static Outcome decode_external(const Forged& message, const char* name) {
  size_t before = mapped_bytes();
  uint8* buffer = message.build();
  void* data = null;
  word length = 0;
  bool success;
  { MessageDecoder decoder(buffer);
    success = decoder.decode_external_data(&data, &length);
  }
  if (success) {
    free(buffer);  // As free_data_but_keep_externals: the data is the caller's.
    free(data);
  } else {
    MessageDecoder::deallocate(buffer);
  }
  if (mapped_bytes() > before) FATAL("%s: %zu bytes leaked", name, mapped_bytes() - before);
  return success ? DECODED : REFUSED;
}

static void expect(Outcome actual, Outcome expected, const char* name) {
  if (actual != expected) FATAL("%s: %s", name, expected == DECODED ? "refused" : "decoded");
}

static void run(Program* program) {
#ifdef __GLIBC__
  // A fixed threshold: the large blocks are always mapped.
  mallopt(M_MMAP_THRESHOLD, 128 * 1024);
#endif
  ProcessGroup* group = ProcessGroup::create(1, program);

  { // The well-formed reference: [5, an out-of-line byte array].
    Forged m;
    m.byte(TAG_ARRAY); m.cardinal(2);
    m.byte(TAG_POSITIVE_SMI); m.cardinal(5);
    m.byte(TAG_BYTE_ARRAY); m.block(new_block(LARGE), LARGE);
    expect(decode_for_process(program, group, m, "reference"), DECODED, "reference");
  }
  { // A truncated encoding: an array of three elements, one encoded.
    Forged m;
    m.byte(TAG_ARRAY); m.cardinal(3);
    m.byte(TAG_POSITIVE_SMI); m.cardinal(5);
    expect(decode_for_process(program, group, m, "truncated"), REFUSED, "truncated");
  }
  { // An array count far beyond the encoding.
    Forged m;
    m.byte(TAG_ARRAY); m.cardinal(static_cast<uword>(1) << 30);
    m.byte(TAG_POSITIVE_SMI); m.cardinal(5);
    expect(decode_for_process(program, group, m, "huge count"), REFUSED, "huge count");
  }
  { // An out-of-line tag without a block.
    Forged m;
    m.byte(TAG_BYTE_ARRAY);
    expect(decode_for_process(program, group, m, "missing block"), REFUSED, "missing block");
  }
  { // Two out-of-line tags, one block: the first is taken, given back, freed.
    Forged m;
    m.byte(TAG_ARRAY); m.cardinal(2);
    m.byte(TAG_BYTE_ARRAY); m.byte(TAG_STRING);
    m.block(new_block(LARGE), LARGE);
    expect(decode_for_process(program, group, m, "one block short"), REFUSED, "one block short");
  }
  { // A block left over (the old decoder leaked it with the message).
    Forged m;
    m.byte(TAG_POSITIVE_SMI); m.cardinal(5);
    m.block(new_block(LARGE), LARGE);
    expect(decode_for_process(program, group, m, "block left over"), REFUSED, "block left over");
  }
  { // More blocks than the decoder's externals table: nothing is read, all
    // are freed.
    Forged m;
    m.byte(TAG_POSITIVE_SMI); m.cardinal(5);
    for (int i = 0; i < 9; i++) m.block(new_block(LARGE), LARGE);
    expect(decode_for_process(program, group, m, "nine blocks"), REFUSED, "nine blocks");
  }
  { // A header count above the limit (the table has none).
    Forged m;
    m.byte(TAG_POSITIVE_SMI); m.cardinal(5);
    m.set_header(2, 0xffffffff);
    // Only the decoder sees the forged count (deallocate would read a table
    // of that many entries: the encoder never writes one).
    uint8* buffer = m.build();
    { MessageDecoder decoder(buffer);
      void* data = null;
      word length = 0;
      if (decoder.decode_external_data(&data, &length)) FATAL("forged count: decoded");
    }
    free(buffer);
  }
  { // An encoding length above the size limit.
    Forged m;
    m.byte(TAG_POSITIVE_SMI); m.cardinal(5);
    m.set_header(MESSAGING_ENCODING_MAX_SIZE + 1, 0);
    expect(decode_for_process(program, group, m, "size above the limit"), REFUSED, "size above the limit");
  }
  { // A block length at the size limit: the block is not allocated over.
    Forged m;
    m.byte(TAG_BYTE_ARRAY);
    m.block(new_block(LARGE), MESSAGING_ENCODING_MAX_SIZE);
    expect(decode_for_process(program, group, m, "block length"), REFUSED, "block length");
  }
  { // Nesting beyond the decoder's limit.
    Forged m;
    for (int i = 0; i < MESSAGING_DECODING_MAX_NESTING + 1; i++) {
      m.byte(TAG_ARRAY); m.cardinal(1);
    }
    m.byte(TAG_POSITIVE_SMI); m.cardinal(0);
    expect(decode_for_process(program, group, m, "nesting"), REFUSED, "nesting");
  }

  // The external handlers' decoder: the data is the message's only block,
  // or inline data with no block.
  { Forged m;
    m.byte(TAG_BYTE_ARRAY); m.block(new_block(LARGE), LARGE);
    expect(decode_external(m, "external block"), DECODED, "external block");
  }
  { Forged m;
    m.byte(TAG_BYTE_ARRAY_INLINE); m.cardinal(3); m.byte(1); m.byte(2); m.byte(3);
    expect(decode_external(m, "external inline"), DECODED, "external inline");
  }
  { // A second block would be left over when the data is handed out.
    Forged m;
    m.byte(TAG_BYTE_ARRAY); m.block(new_block(LARGE), LARGE); m.block(new_block(LARGE), LARGE);
    expect(decode_external(m, "external two blocks"), REFUSED, "external two blocks");
  }
  { // Inline data with a block left over.
    Forged m;
    m.byte(TAG_BYTE_ARRAY_INLINE); m.cardinal(1); m.byte(7);
    m.block(new_block(LARGE), LARGE);
    expect(decode_external(m, "external inline with a block"), REFUSED, "external inline with a block");
  }
  { // Inline data past the encoding.
    Forged m;
    m.byte(TAG_BYTE_ARRAY_INLINE); m.cardinal(100); m.byte(7);
    expect(decode_external(m, "external inline past the end"), REFUSED, "external inline past the end");
  }

  // Random encodings without blocks: any outcome but a crash.
  uint32 state = 0x12345678;
  for (int i = 0; i < 3000; i++) {
    Forged m;
    state = state * 1103515245 + 12345;
    int length = 1 + (state >> 16) % 48;
    for (int j = 0; j < length; j++) {
      state = state * 1103515245 + 12345;
      uint8 value = static_cast<uint8>(state >> 16);
      // Mostly small tags and small cardinals, so values nest and decode.
      if ((state >> 8) % 4 != 0) value = value % 14;
      m.byte(value);
    }
    decode_for_process(program, group, m, "random");
  }

  delete group;
}

}  // namespace toit

int main(int argc, char** argv) {
  using namespace toit;
  if (argc != 2) FATAL("expected fixture source");
  FlashRegistry::set_up();
  OS::set_up();
  ObjectMemory::set_up();
  auto bundle = SnapshotBundle::invalid();
  {
    compiler::Compiler compiler;
    bundle = compiler.compile(argv[1], null, null, {
      .dep_file = null,
      .dep_format = compiler::Compiler::DepFormat::none,
      .project_root = null,
      .force = false,
      .werror = true,
    });
  }
  if (!bundle.is_valid()) FATAL("fixture compilation failed");
  {
    VM vm;
    auto image = bundle.snapshot().read_image(null);
    run(image.program());
    image.release();
  }
  free(bundle.buffer());
  ObjectMemory::tear_down();
  OS::tear_down();
  FlashRegistry::tear_down();
  return 0;
}
