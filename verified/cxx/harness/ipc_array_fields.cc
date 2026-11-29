// Copyright (C) 2026 Toit contributors.

#include "prelude.h"
#define protected public
#define private public
#include "messaging.cc"
#undef private
#undef protected

using namespace toit;

// The fields of a byte array in an inter-process message (src/messaging.h,
// the format): inline, its tag, its length and its bytes; out of line, its
// tag in the encoding and its block in the table of the message's header
// (pointer and length). Both passes, then the native readers.
int main() {
  static_assert(WORD_BIT_SIZE == CXXV_WORD_BITS, "target word width");
  word length = nondet_word();
  CXXV_ASSUME(length >= 0 && length < MESSAGING_ENCODING_MAX_SIZE);
  bool inlined = nondet_bool();
  CXXV_ASSUME(!inlined || length <= MESSAGING_ENCODING_MAX_INLINED_SIZE);
  uint8 tag = inlined ? TAG_BYTE_ARRAY_INLINE : TAG_BYTE_ARRAY;
  uint8* pointer = reinterpret_cast<uint8*>(nondet_ulong());
  word digits = 1;
  for (uword value = length; value >= 128; value >>= 7) ++digits;
  // The encoding: the tag and the length (the inline bytes follow), or the
  // tag alone.
  word extent = inlined ? 1 + digits : 1;
  unsigned blocks = inlined ? 0 : 1;
  word message_size = messaging_encoding_offset(blocks) + extent;
  alignas(8) uint8 storage[MESSAGING_HEADER_SIZE + sizeof(uint8*) + sizeof(uint32) + 1 + (WORD_BIT_SIZE + 6) / 7];
  bool sizing = nondet_bool();
  MessageEncoder encoder(nullptr, sizing ? nullptr : storage, message_size, blocks, MESSAGE_FORMAT_IPC, false);
  if (inlined) {
    encoder.write_uint8(tag);
    CXXV_ASSERT(encoder.size() == 1, "the discriminator consumes one byte");
    encoder.write_cardinal(length);
    CXXV_ASSERT(encoder.size() == extent, "tag and length leave the cursor at the payload");
  } else {
    encoder.write_block(tag, pointer, length);
    CXXV_ASSERT(encoder.size() == extent && encoder.blocks_ == 1, "an out-of-line block is its tag in the encoding");
  }
  bool finished = encoder.finish();
  CXXV_ASSERT(finished, "the message fits its measured size and fills its table");
  if (sizing) return 0;
  uint32 header[2];
  memcpy(header, storage, sizeof(header));
  CXXV_ASSERT(header[0] == static_cast<uint32>(extent) && header[1] == blocks, "the header: the encoding's length, the blocks");
  if (!inlined) {
    uint8* entry;
    uint32 entry_length;
    memcpy(&entry, storage + MESSAGING_HEADER_SIZE, sizeof(entry));
    memcpy(&entry_length, storage + MESSAGING_HEADER_SIZE + sizeof(uint8*), sizeof(entry_length));
    CXXV_ASSERT(reinterpret_cast<uword>(entry) == reinterpret_cast<uword>(pointer) && entry_length == static_cast<uint32>(length),
                "the table holds the block's pointer and length");
  }
  MessageDecoder reader(storage);
  CXXV_ASSERT(reader.success() && reader.size_ == extent && reader.block_count_ == blocks, "read the header back");
  uint8 actual_tag = reader.read_uint8();
  CXXV_ASSERT(actual_tag == tag && reader.success() && reader.cursor_ == 1, "recover the exact tag");
  if (inlined) {
    uword actual_length = reader.read_cardinal();
    CXXV_ASSERT(actual_length == static_cast<uword>(length) && reader.success() && reader.cursor_ == extent,
                "recover the exact length and reach the inline bytes");
  } else {
    uint8* decoded = nullptr;
    word decoded_length = -1;
    bool block = reader.read_block(&decoded, &decoded_length);
    CXXV_ASSERT(block && reinterpret_cast<uword>(decoded) == reinterpret_cast<uword>(pointer) && decoded_length == length &&
                reader.blocks_read_ == 1 && reader.cursor_ == extent,
                "the block is the table's entry: all pointer bits and the exact length");
    CXXV_ASSERT(!reader.read_block(&decoded, &decoded_length), "refuse a block beyond the table");
  }
}
