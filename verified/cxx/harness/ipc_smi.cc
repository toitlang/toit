// Copyright (C) 2026 Toit contributors.

#include "prelude.h"
// The message the disposal frees: an integer leaf has no out-of-line block.
static void* disposed_message;
static unsigned frees;
static void observe_free(void* block) {
  CXXV_ASSERT(block == disposed_message && frees++ == 0, "integer leaves release only their message, once");
}

#define free observe_free
#define protected public
#define private public
#include "ipc_scalar_messaging.inc"
#undef private
#undef protected
#undef free

using namespace toit;

LargeInteger* ObjectHeap::allocate_large_integer(int64) {
  CXXV_ASSERT(false, "a same-width tagged integer decodes without heap allocation");
  return nullptr;
}

int main() {
  static_assert(WORD_BIT_SIZE == CXXV_WORD_BITS, "target word width");
  word value = nondet_word();
  CXXV_ASSUME(Smi::is_valid(value));
  auto* input = Smi::from(value);
  int depth = nondet_int();
  CXXV_ASSUME(depth >= 0 && depth < MESSAGING_ENCODING_MAX_NESTING);
  static_assert(MESSAGING_ENCODING_MAX_NESTING <= MESSAGING_DECODING_MAX_NESTING, "receiver admits every sender depth");

  MessageEncoder sizing(nullptr);
  sizing.nesting_ = depth;
  bool sized = sizing.encode(input);
  word size = sizing.size();
  CXXV_ASSERT(sized && size >= 2 && size <= 1 + (WORD_BIT_SIZE + 6) / 7 &&
              sizing.total_size() == size && sizing.externals_count() == 0,
              "size a tagged integer with no external charge");
  word message_size = sizing.buffer_size();
  CXXV_ASSERT(message_size == MESSAGING_HEADER_SIZE + size, "a message without blocks: the header, then the encoding");
  alignas(8) uint8 storage[MESSAGING_HEADER_SIZE + 1 + (WORD_BIT_SIZE + 6) / 7];
  MessageEncoder writing(nullptr, storage, message_size, 0, MESSAGE_FORMAT_IPC, false);
  writing.nesting_ = depth;
  bool written = writing.encode(input);
  CXXV_ASSERT(written && writing.size() == size && writing.total_size() == size &&
              writing.externals_count() == 0 && writing.transferred_count_ == 0 && writing.copied_count_ == 0,
              "write exactly the sized bytes without registering owners");
  uint32 header[2];
  memcpy(header, storage, sizeof(header));
  CXXV_ASSERT(header[0] == static_cast<uint32>(size) && header[1] == 0, "the header: the encoding's length, no blocks");
  CXXV_ASSERT(storage[MESSAGING_HEADER_SIZE] == (value < 0 ? TAG_NEGATIVE_SMI : TAG_POSITIVE_SMI), "wire tag identifies sign");

  if (nondet_bool()) {
    MessageDecoder reader(storage);
    reader.nesting_ = depth;
    Object* result = reader.decode();
    CXXV_ASSERT(reinterpret_cast<uword>(result) == reinterpret_cast<uword>(input) &&
                reader.success() && reader.cursor_ == size && reader.size_ == size &&
                reader.externals_count() == 0 && reader.block_count_ == 0,
                "decode the exact original integer and consume the complete leaf");
  } else {
    disposed_message = storage;
    MessageDecoder::deallocate(storage);
    CXXV_ASSERT(frees == 1, "native disposal frees the message of an integer leaf, and nothing else");
  }
}
