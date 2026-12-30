// Copyright (C) 2022 Toitware ApS.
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

#include "messaging.h"
#include <toit/toit.h>

#include "flags.h"
#include "objects.h"
#include "process.h"
#include "scheduler.h"
#include "vm.h"

#include "objects_inline.h"

namespace toit {

enum MessageTag {
  TAG_OVERFLOWN = 0,
  TAG_POSITIVE_SMI,
  TAG_NEGATIVE_SMI,
  TAG_NULL,
  TAG_TRUE,
  TAG_FALSE,
  TAG_ARRAY,
  TAG_DOUBLE,
  TAG_LARGE_INTEGER,
  TAG_MAP,

  // MessageEncoder::encode_copy() relies on the fact that 'inline' tags
  // for strings and byte arrays directly follow their non-inline variants.
  TAG_STRING,
  TAG_STRING_INLINE,
  TAG_BYTE_ARRAY,
  TAG_BYTE_ARRAY_INLINE,
};

static const int TISON_VERSION = 1;

// The first 4 bytes of a TISON message is a marker that starts with
// a non-ASCII character. This makes it trivial to distinguish a TISON
// message from a similar message encoded to JSON or UBJSON.
static const uint32 TISON_MARKER        = 0xa68900f7;
static const uint32 TISON_VERSION_MASK  = 0x0000ff00;
static const uint32 TISON_VERSION_SHIFT = 8;

class NestingTracker {
 public:
  NestingTracker(int* nesting) : nesting_(nesting) {
    (*nesting)++;
  }

  ~NestingTracker() {
    (*nesting_)--;
  }

 private:
  int* nesting_;
};

SystemMessage::SystemMessage(int type, int gid, int pid, MessageEncoder* encoder)
    : type_(type)
    , gid_(gid)
    , pid_(pid)
    , data_(encoder->take_buffer()) {}

void SystemMessage::free_data_and_externals() {
  MessageDecoder::deallocate(data_);
  data_ = null;
}

MessageEncoder::MessageEncoder(Process* process, uint8* buffer, word size, unsigned externals,
                               MessageFormat format, bool take_ownership_of_buffer)
    : process_(process)
    , program_(process ? process->program() : null)
    , format_(format)
    , take_ownership_of_buffer_(take_ownership_of_buffer) {
  if (buffer == null) return;  // A size pass.
  if (format == MESSAGE_FORMAT_TISON) {
    buffer_ = buffer;
    capacity_ = size;
    return;
  }
  // The encoding follows the header and the table. A buffer too small for
  // them is not written at all: finish() fails.
  message_ = buffer;
  if (externals <= MESSAGING_ENCODING_MAX_EXTERNALS && messaging_encoding_offset(externals) <= size) {
    word offset = messaging_encoding_offset(externals);
    table_size_ = externals;
    buffer_ = buffer + offset;
    capacity_ = size - offset;
  }
}

void MessageEncoder::encode_process_message(uint8* buffer, uint8 value) {
  MessageEncoder encoder(null, buffer, MESSAGING_PROCESS_MESSAGE_SIZE, 0);
  bool ok = encoder.encode(Smi::from(value));
  USE(ok);
  ASSERT(ok);
  encoder.take_buffer();  // Don't free the buffer in the destructor.
}

uint8* MessageEncoder::encode_rpc_error_reply(int id, const char* error, word* size) {
  ASSERT(id >= 0);
  word length = strlen(error);
  ASSERT(length <= RPC_ERROR_REPLY_MAX_ERROR);
  uint8* buffer = unvoid_cast<uint8*>(malloc(RPC_ERROR_REPLY_MAX_BUFFER));
  if (buffer == null) return null;
  MessageEncoder encoder(null, buffer, RPC_ERROR_REPLY_MAX_BUFFER, 0);
  encoder.write_uint8(TAG_ARRAY);
  encoder.write_cardinal(4);
  encoder.write_uint8(TAG_POSITIVE_SMI);
  encoder.write_cardinal(id);
  encoder.write_uint8(TAG_TRUE);
  encoder.write_uint8(TAG_STRING_INLINE);
  encoder.write_cardinal(length);
  encoder.write_bytes(error, length);
  encoder.write_uint8(TAG_NULL);
  ASSERT(encoder.size() <= RPC_ERROR_REPLY_MAX_SIZE);
  // The id and the error are within the bounds above, so the encoding fits.
  if (!encoder.finish()) return null;  // Frees the buffer.
  *size = encoder.size();
  return encoder.take_buffer();
}

MessageEncoder::~MessageEncoder() {
  for (unsigned i = 0; i < copied_count_; i++) {
    free(copied_[i]);
  }
  if (take_ownership_of_buffer_) free(message_);
}

uint8* MessageEncoder::take_buffer() {
  for (unsigned i = 0; i < transferred_count_; i++) {
    ByteArray* array = transferred_[i];
    // Neuter the byte array. The contents of the array is now linked to from
    // an enqueued SystemMessage and will be used to construct a new external
    // byte array in the receiving process.
    array->neuter(process_);

    // Optimization: Eagerly remove any disposing finalizer, so the garbage
    // collector does not have to deal with disposing a neutered byte array.
    array->clear_has_active_finalizer();
  }
  for (unsigned i = 0; i < copied_count_; i++) {
    copied_[i] = null;
  }

  uint8* result = message_;
  message_ = null;
  buffer_ = null;
  capacity_ = 0;
  return result;
}

bool MessageEncoder::finish() {
  if (message_ == null) return true;  // A size pass (or TISON): nothing to complete.
  // The write pass must have had room for the header and the table, fit its
  // room and filled its table; else the passes did not encode the same (the
  // encoding is not used).
  if (buffer_ == null || cursor_ > capacity_ || blocks_ != table_size_) return false;
  uint32 size = static_cast<uint32>(cursor_);
  uint32 count = table_size_;
  memcpy(message_, &size, sizeof(uint32));
  memcpy(message_ + sizeof(uint32), &count, sizeof(uint32));
  return true;
}

bool TisonEncoder::encode(Object* object) {
  ASSERT(encoding_tison());
  uint32 marker = TISON_MARKER | (TISON_VERSION << TISON_VERSION_SHIFT);
  write_uint32(marker);
  if (!encoding_for_size()) {
    ASSERT(payload_size() > 0);
    write_cardinal(payload_size());
  }
  bool result = encode_any(object);
  if (!result || is_too_large()) return false;
  // Compute the number of bytes we need to encode the payload size.
  // Later, when we're not encoding for size, we know the payload size
  // and will encode this before the payload.
  if (encoding_for_size()) {
    uword payload_size = size() - sizeof(uint32);
    ASSERT(payload_size > 0 && payload_size_ == 0);
    // Make the payload size available to the outside.
    payload_size_ = payload_size;
    // Encode the payload size, so the full size is correct.
    write_cardinal(payload_size);
    return true;
  }
  // The write pass must have fit the buffer (its writes check it).
  return fits();
}

bool MessageEncoder::encode_any(Object* object) {
  NestingTracker tracking(&nesting_);
  if (nesting_ > MESSAGING_ENCODING_MAX_NESTING) {
    nesting_too_deep_ = true;
    return false;
  }
  // Stop early: shared objects are encoded for every reference, so the
  // work isn't bounded by the size of the object graph.
  if (is_too_large()) return false;

  if (is_smi(object)) {
    encode_smi(object);
    return true;
  }

  Program* program = program_;
  if (is_instance(object)) {
    Instance* instance = Instance::cast(object);
    Smi* class_id = instance->class_id();
    if (class_id == program->list_class_id()) {
      Object* size = instance->at(Instance::LIST_SIZE_INDEX);
      if (!is_smi(size)) return false;
      return encode_list(instance, 0, Smi::value(size));
    } else if (class_id == program->list_slice_class_id()) {
      return encode_list_slice(instance);
    } else if (class_id == program->map_class_id()) {
      return encode_map(instance);
    } else if (class_id == program->byte_array_cow_class_id()) {
      return encode_copy(object, TAG_BYTE_ARRAY);
    } else if (class_id == program->byte_array_slice_class_id()) {
      return encode_copy(object, TAG_BYTE_ARRAY);
    } else if (class_id == program->string_byte_slice_class_id()) {
      return encode_copy(object, TAG_BYTE_ARRAY);
    } else if (class_id == program->string_slice_class_id()) {
      return encode_copy(object, TAG_STRING);
    } else {
      problematic_class_id_ = Smi::value(class_id);
    }
  } else if (object == program->null_object()) {
    write_uint8(TAG_NULL);
    return true;
  } else if (object == program->true_object()) {
    write_uint8(TAG_TRUE);
    return true;
  } else if (object == program->false_object()) {
    write_uint8(TAG_FALSE);
    return true;
  } else if (is_byte_array(object)) {
    return encode_byte_array(ByteArray::cast(object));
  } else if (is_double(object)) {
    write_uint8(TAG_DOUBLE);
    write_uint64(bit_cast<uint64>(Double::cast(object)->value()));
    return true;
  } else if (is_string(object)) {
    return encode_copy(object, TAG_STRING);
  } else if (is_array(object)) {
    Array* array = Array::cast(object);
    return encode_array(array, 0, array->length());
  } else if (is_large_integer(object)) {
    write_uint8(TAG_LARGE_INTEGER);
    write_uint64(bit_cast<uint64>(LargeInteger::cast(object)->value()));
    return true;
  } else if (is_heap_object(object)) {
    if (!encoding_tison()) {
      printf("[message encoder: cannot encode object with class tag = %d]\n", HeapObject::cast(object)->class_tag());
    }
  }
  return false;
}

void MessageEncoder::encode_smi(Object* object) {
  word value = Smi::value(object);
  if (value >= 0) {
    write_uint8(TAG_POSITIVE_SMI);
    write_cardinal(value);
  } else {
    write_uint8(TAG_NEGATIVE_SMI);
    write_cardinal(-value);
  }
}

bool MessageEncoder::encode_array(Array* object, word from, word to) {
  // The range comes from the fields of lists and list slices, which Toit
  // code can set to anything.
  if (from < 0 || from > to || to > object->length()) return false;
  // The receiver can't decode an array longer than a process heap holds (a
  // crafted program can have one in its program heap).
  if (to - from > Array::max_length_in_process()) return false;
  write_uint8(TAG_ARRAY);
  write_cardinal(to - from);
  for (word i = from; i < to; i++) {
    if (!encode_any(object->at(i))) return false;
  }
  return true;
}

bool MessageEncoder::encode_list_slice(Instance* instance) {
  Object* from_object = instance->at(Instance::LIST_SLICE_FROM_INDEX);
  Object* to_object = instance->at(Instance::LIST_SLICE_TO_INDEX);
  if (!is_smi(from_object) || !is_smi(to_object)) return false;
  word from = Smi::value(from_object);
  word to = Smi::value(to_object);
  Object* backing_object = instance->at(Instance::LIST_SLICE_LIST_INDEX);
  if (is_array(backing_object)) {
    Array* backing = Array::cast(backing_object);
    return encode_array(backing, from, to);
  } else if (is_instance(backing_object)) {
    Instance* backing = Instance::cast(backing_object);
    Smi* backing_class_id = backing->class_id();
    if (backing_class_id != program_->list_class_id()) {
      problematic_class_id_ = Smi::value(backing_class_id);
      return false;
    }
    return encode_list(backing, from, to);
  } else {
    return false;
  }
}

bool MessageEncoder::encode_list(Instance* instance, word from, word to) {
  // Only encode elements that are in the list. The size field is an ordinary
  // instance field and not necessarily within the backing array: encode_array
  // checks that.
  Object* size = instance->at(Instance::LIST_SIZE_INDEX);
  if (!is_smi(size) || to > Smi::value(size)) return false;
  Object* backing = instance->at(Instance::LIST_ARRAY_INDEX);
  if (is_smi(backing)) return false;
  Smi* class_id = HeapObject::cast(backing)->class_id();
  if (class_id == program_->array_class_id()) {
    Array* array = Array::cast(backing);
    return encode_array(array, from, to);
  } else if (class_id == program_->large_array_class_id()) {
    if (!encoding_tison()) {
      printf("[message encoder: cannot encode large array]\n");
    }
  }
  return false;
}

bool MessageEncoder::encode_map(Instance* instance) {
  write_uint8(TAG_MAP);

  Object* object = instance->at(Instance::MAP_BACKING_INDEX);
  if (is_smi(object)) return false;
  HeapObject* backing = HeapObject::cast(object);

  object = instance->at(Instance::MAP_SIZE_INDEX);
  if (!is_smi(object)) return false;
  word size = Smi::value(object);
  if (size < 0) return false;
  // Nor a map whose backing is longer than that.
  if (size > Array::max_length_in_process() / 2) return false;

  write_cardinal(size);
  if (size == 0) return true;  // Do this before looking at the backing, which may be null.
  // The number of used slots in the backing. The size and the backing are
  // ordinary instance fields, which Toit code can set to anything, so the
  // entries are bounded by the backing, not by the size.
  word limit = -1;
  Smi* class_id = backing->class_id();
  if (class_id == program_->list_class_id()) {
    Instance* list = Instance::cast(backing);
    object = list->at(Instance::LIST_SIZE_INDEX);
    if (!is_smi(object)) return false;
    limit = Smi::value(object);
    if (limit < 0) return false;
    object = list->at(Instance::LIST_ARRAY_INDEX);
    if (is_smi(object)) return false;
    backing = HeapObject::cast(object);
  }
  class_id = backing->class_id();
  if (class_id != program_->array_class_id()) {
    if (class_id == program_->large_array_class_id()) {
      printf("[message encoder: cannot encode large map]\n");
    }
    return false;
  }
  Array* array = Array::cast(backing);
  if (limit < 0) {
    limit = array->length();
  } else if (limit > array->length()) {
    return false;
  }
  word count = 0;
  for (word i = 0; count < size && i + 1 < limit; i += 2) {
    Object* key = array->at(i);
    Object* value = array->at(i + 1);
    if (is_smi(key) || HeapObject::cast(key)->class_id() != program_->tombstone_class_id()) {
      if (!encode_any(key)) return false;
      if (!encode_any(value)) return false;
      count++;
    }
  }
  // The map has fewer entries than its size field claims.
  return count == size;
}

bool MessageEncoder::reserve_external() {
  if (externals_count_ >= MESSAGING_ENCODING_MAX_EXTERNALS) {
    too_many_externals_ = true;
    return false;
  }
  externals_count_++;
  return true;
}

bool MessageEncoder::encode_byte_array(ByteArray* object) {
  if (encoding_tison() || !object->has_owned_external_memory()) {
    return encode_copy(object, TAG_BYTE_ARRAY);
  }

  // A repeated reference must not give two decoded arrays ownership of the
  // same allocation. Copy subsequent occurrences before the first transfer
  // is committed and the original array is neutered.
  for (unsigned i = 0; i < transferred_count_; i++) {
    if (transferred_[i] == object) return encode_copy(object, TAG_BYTE_ARRAY);
  }

  ASSERT(!encoding_tison());
  if (!reserve_external()) return false;
  ByteArray::Bytes bytes(object);
  if (bytes.length() > MESSAGING_ENCODING_MAX_SIZE - total_size()) {
    too_large_ = true;
    return false;
  }
  external_bytes_ += bytes.length();
  write_block(TAG_BYTE_ARRAY, bytes.address(), bytes.length());
  transferred_[transferred_count_++] = object;
  return true;
}

#ifndef TOIT_EMBEDDED
bool MessageEncoder::encode_arguments(char** argv, int argc) {
  write_uint8(TAG_ARRAY);
  write_cardinal(argc);
  for (int i = 0; i < argc; i++) {
    word length = strlen(argv[i]);
    write_uint8(TAG_STRING_INLINE);
    write_cardinal(length);
    write_bytes(argv[i], length);
  }
  return finish();
}

bool MessageEncoder::encode_bundles(SnapshotBundle system, SnapshotBundle application) {
  // The boot program (system/extensions/host/toit.run.toit) gets the two
  // bundles and, if the application must run as an untrusted container, a
  // third entry that is true.
  bool untrusted = Flags::untrusted;
  write_uint8(TAG_ARRAY);
  write_cardinal(untrusted ? 3 : 2);
  bool ok = encode_bytes_external(system.buffer(), system.size()) &&
      encode_bytes_external(application.buffer(), application.size());
  if (ok && untrusted) write_uint8(TAG_TRUE);
  return ok && finish();
}
#endif

bool MessageEncoder::encode_bytes_external(void* data, word length, bool free_on_failure) {
  if (encoding_tison()) return false;
  if (!reserve_external()) return false;
  if (!encoding_for_size() && free_on_failure) {
    copied_[copied_count_++] = data;
  }
  // The table holds content lengths (the decoder refuses others; the
  // destructor frees the data when it is the encoder's).
  if (length < 0 || length >= MESSAGING_ENCODING_MAX_SIZE) return false;
  write_block(TAG_BYTE_ARRAY, data, length);
  return true;
}

bool MessageEncoder::encode_external_data(void* data, word length, bool free_on_failure) {
  if (length != 0) return encode_bytes_external(data, length, free_on_failure);
  if (encoding_tison()) return false;
  write_uint8(TAG_BYTE_ARRAY_INLINE);
  write_uint8(0);  // The length: the cardinal 0 is one byte.
  return true;
}

bool MessageEncoder::encode_rpc_reply_external(int id,
                                               bool is_exception, const char* exception,
                                               void* data, word length, bool free_on_failure) {
  if (encoding_tison()) return false;

  // Either:
  // - it's an exception: [id, true, exception-string, null], or
  // - it's not an exception: [id, false, data].
  write_uint8(TAG_ARRAY);
  write_cardinal(is_exception ? 4 : 3);  // Length.
  // Slot 0:
  write_uint8(TAG_POSITIVE_SMI);
  write_cardinal(id);

  if (is_exception) {
    // Slot 1:
    write_uint8(TAG_TRUE);

    // Slot 2:
    // Inline the exception message.
    int exception_length = strnlen(exception, MESSAGING_ENCODING_MAX_INLINED_SIZE + 1);
    if (exception_length > MESSAGING_ENCODING_MAX_INLINED_SIZE) return false;
    write_uint8(TAG_STRING_INLINE);
    write_cardinal(exception_length);
    write_bytes(exception, exception_length);

    // Slot 3:
    // No stack information.
    write_uint8(TAG_NULL);
    return true;
  } else {
    // Slot 2:
    write_uint8(TAG_FALSE);  // Not an exception.

    // Slot 3:
    return encode_external_data(data, length, free_on_failure);
  }
}

bool MessageEncoder::encode_copy(Object* object, int tag) {
  ASSERT(tag == TAG_STRING || tag == TAG_BYTE_ARRAY);
  ASSERT(TAG_STRING_INLINE == TAG_STRING + 1);
  ASSERT(TAG_BYTE_ARRAY_INLINE == TAG_BYTE_ARRAY + 1);

  const uint8* source;
  word length = 0;
  if (!object->byte_content(program_, &source, &length, STRINGS_OR_BYTE_ARRAYS)) {
    // TODO(kasper): Report meaningful error.
    return false;
  }
  // A sandboxed program can hold strings that aren't valid UTF-8 (crafted
  // literals, or string slices with crafted bounds), and the receiver
  // relies on its strings being valid.
  if (tag == TAG_STRING && process_ != null && process_->policy()->restricts_messaging() &&
      !Utils::is_valid_utf_8(source, length)) {
    return false;
  }
  // The content goes into the encoding or out of line: check it against
  // what is left, so that the sizes can't overflow a 32-bit word.
  if (length > MESSAGING_ENCODING_MAX_SIZE - total_size()) {
    too_large_ = true;
    return false;
  }

  // To avoid too many small allocations, we inline the content of the small strings or byte arrays.
  // A message has room for only a few out-of-line blocks. Once they are used,
  // further copies are inlined, too. (Both passes see the same count.)
  bool externals_used_up = externals_count_ >= MESSAGING_ENCODING_MAX_EXTERNALS;
  if (encoding_tison() || length <= MESSAGING_ENCODING_MAX_INLINED_SIZE || externals_used_up) {
    write_uint8(tag + 1);
    write_cardinal(length);
    write_bytes(source, length);
    return true;
  }

  ASSERT(!encoding_tison());
  // Reserve during the size pass too. Check before malloc so quota failure
  // cannot leak an allocation that has not entered the cleanup table yet.
  if (!reserve_external()) return false;
  external_bytes_ += length;
  void* data = null;
  if (!encoding_for_size()) {
    // Strings are '\0'-terminated, so we need to make sure the allocated
    // memory is big enough for that.
    int extra = (tag == TAG_STRING) ? 1 : 0;
    int heap_tag = (tag == TAG_STRING) ? EXTERNAL_STRING_MALLOC_TAG : EXTERNAL_BYTE_ARRAY_MALLOC_TAG;
    HeapTagScope scope(ITERATE_CUSTOM_TAGS + heap_tag);
    data = malloc(length + extra);
    if (data == null) {
      malloc_failed_ = true;
      return false;
    }
    copied_[copied_count_++] = data;
    // A string slice's content isn't followed by a '\0' (and a crafted
    // slice can wrap a byte array): copy the content and terminate it.
    memcpy(data, source, length);
    if (extra != 0) static_cast<uint8*>(data)[length] = 0;
  }
  write_block(tag, data, length);
  return true;
}

void MessageEncoder::write_block(uint8 tag, void* data, word length) {
  write_uint8(tag);
  // Blocks beyond the table are counted up to one (finish then fails).
  if (blocks_ > table_size_) return;
  unsigned index = blocks_++;
  if (index < table_size_) {
    // The table: the blocks' pointers, then their lengths.
    uint8* table = message_ + MESSAGING_HEADER_SIZE;
    memcpy(table + index * sizeof(void*), &data, sizeof(void*));
    uint32 block_length = static_cast<uint32>(length);
    memcpy(table + table_size_ * sizeof(void*) + index * sizeof(uint32), &block_length, sizeof(uint32));
  }
}

void MessageEncoder::write_bytes(const void* data, word length) {
  // The size pass has no room (capacity_ is 0): it never writes.
  if (0 < length && length <= capacity_ - cursor_) {
    memcpy(&buffer_[cursor_], data, length);
  }
  cursor_ += length;
}

void MessageEncoder::write_cardinal(uword value) {
  while (value >= 128) {
    write_uint8((uint8) (value % 128 + 128));
    value >>= 7;
  }
  write_uint8((uint8) value);
}

void MessageEncoder::write_uint32(uint32 value) {
  write_bytes(&value, sizeof(uint32));
}

void MessageEncoder::write_uint64(uint64 value) {
  write_bytes(&value, sizeof(uint64));
}

MessageDecoder::MessageDecoder(Process* process,
                               const uint8* buffer,
                               word size,
                               MessageFormat format)
    : process_(process)
    , program_(process ? process->program() : null)
    , buffer_(buffer)
    , size_(size)
    , format_(format) {}

MessageDecoder::MessageDecoder(Process* process, const uint8* message)
    : process_(process)
    , program_(process->program())
    , format_(MESSAGE_FORMAT_IPC) {
  read_header(message);
}

MessageDecoder::MessageDecoder(const uint8* message)
    : format_(MESSAGE_FORMAT_IPC) {
  read_header(message);
}

void MessageDecoder::read_header(const uint8* message) {
  const uint32* header = reinterpret_cast<const uint32*>(message);
  uint32 size = header[0];
  uint32 count = header[1];
  // The encoder writes at most that many blocks and an encoding below the
  // size limit; another message is malformed (and nothing of it is read).
  if (count > MESSAGING_ENCODING_MAX_EXTERNALS || size > MESSAGING_ENCODING_MAX_SIZE) {
    status_ = DECODE_MALFORMED_INPUT;
    return;
  }
  block_data_ = reinterpret_cast<uint8* const*>(message + MESSAGING_HEADER_SIZE);
  block_lengths_ = reinterpret_cast<const uint32*>(message + MESSAGING_HEADER_SIZE + count * sizeof(uint8*));
  block_count_ = count;
  buffer_ = message + messaging_encoding_offset(count);
  size_ = size;
}

Object* MessageDecoder::decode() {
  ASSERT(!decoding_tison());
  Object* result = decode_any();
  if (!success()) return result;
  // The decoded objects own every block of the message: a message with a
  // block left over was not made by the encoder.
  if (blocks_read_ != block_count_) return mark_malformed();
  return result;
}

bool MessageDecoder::read_block(uint8** data, word* length) {
  if (blocks_read_ >= block_count_) return false;
  uint32 block_length = block_lengths_[blocks_read_];
  if (block_length >= MESSAGING_ENCODING_MAX_SIZE) return false;
  *data = block_data_[blocks_read_];
  *length = block_length;
  blocks_read_++;
  return true;
}

bool MessageDecoder::decode_process_message(const uint8* message, int* value) {
  // There is no process to allocate in or to take the null object from, so
  // only an integer in the range of 'int' is read; anything else (any
  // unrestricted process can send any message as a system message) is
  // refused without decoding it.
  MessageDecoder decoder(message);
  int tag = decoder.read_uint8();
  if (tag != TAG_POSITIVE_SMI && tag != TAG_NEGATIVE_SMI) return false;
  uword magnitude = decoder.read_cardinal();
  if (!decoder.success() || magnitude > INT_MAX) return false;
  int result = static_cast<int>(magnitude);
  *value = (tag == TAG_POSITIVE_SMI) ? result : -result;
  return true;
}

bool MessageDecoder::decode_rpc_reply_id(const uint8* message, int* id) {
  MessageDecoder decoder(message);
  if (decoder.read_uint8() != TAG_ARRAY) return false;
  decoder.read_cardinal();
  if (decoder.read_uint8() != TAG_POSITIVE_SMI) return false;
  uword value = decoder.read_cardinal();
  if (!decoder.success() || value > INT_MAX) return false;
  *id = static_cast<int>(value);
  return true;
}

ExternalAdmission MessageDecoder::register_external_allocations() {
  ASSERT(!decoding_tison());
  return process_->adopt_external_allocations(externals_sizes_, externals_count());
}

void MessageDecoder::remove_disposing_finalizers() {
  ASSERT(!decoding_tison());
  // The program can't reach the objects, but they stay on the heap until the
  // next collection. Until then the message may be decoded again, into new
  // objects over the same blocks: a block must have one owner on the heap.
  for (unsigned i = 0; i < externals_count(); i++) {
    HeapObject* object = externals_[i];
    if (is_byte_array(object)) {
      ByteArray::cast(object)->disown_external_memory();
    } else {
      String::cast(object)->disown_external_memory();
    }
    object->clear_has_active_finalizer();
  }
}

void MessageDecoder::register_external(HeapObject* object, word length) {
  ASSERT(!decoding_tison());
  unsigned index = externals_count();
  if (index >= ARRAY_SIZE(externals_)) {
    FATAL("[message decoder: too many externals: %d]", index + 1);
  }
  externals_[index] = object;
  externals_sizes_[index] = length;
  externals_count_++;
}

Object* TisonDecoder::decode() {
  ASSERT(decoding_tison());
  uint32 expected = TISON_MARKER | (TISON_VERSION << TISON_VERSION_SHIFT);
  uint32 marker = read_uint32();
  // A wrong marker simply means the input isn't (this version of) TISON. This
  // is a recoverable, caller-facing condition surfaced as a thrown exception,
  // so we must not print diagnostics: callers routinely probe whether some
  // bytes are TISON by decoding inside a 'catch' (see e.g. the assets tool).
  if (marker != expected) return mark_malformed();
  word payload_size = read_cardinal();
  if (payload_size != remaining()) return mark_malformed();
  Object* result = decode_any();
  if (!success()) return result;
  if (remaining() != 0) return mark_malformed();
  return result;
}

Object* MessageDecoder::decode_any() {
  // Arrays and maps recurse; deeply nested input would exhaust the native
  // stack.
  NestingTracker tracking(&nesting_);
  if (nesting_ > MESSAGING_DECODING_MAX_NESTING) return mark_malformed();
  int tag = read_uint8();
  switch (tag) {
    case TAG_OVERFLOWN:
      return mark_malformed();
    // A smi of the encoder may be outside the smi range of this VM (TISON
    // written by a 64-bit VM, read by a 32-bit one): its magnitude is read
    // with 64 bits and the value is made canonical by decode_integer.
    case TAG_POSITIVE_SMI: {
      uint64 value = read_cardinal_64();
      if (value > static_cast<uint64>(INT64_MAX)) return mark_malformed();
      return decode_integer(static_cast<int64>(value));
    }
    case TAG_NEGATIVE_SMI: {
      uint64 value = read_cardinal_64();
      if (value > static_cast<uint64>(INT64_MAX)) return mark_malformed();
      return decode_integer(-static_cast<int64>(value));
    }
    case TAG_NULL:
      return program_->null_object();
    case TAG_TRUE:
      return program_->true_object();
    case TAG_FALSE:
      return program_->false_object();
    case TAG_STRING:
      return decode_string(false);
    case TAG_STRING_INLINE:
      return decode_string(true);
    case TAG_ARRAY:
      return decode_array();
    case TAG_MAP:
      return decode_map();
    case TAG_BYTE_ARRAY:
      return decode_byte_array(false);
    case TAG_BYTE_ARRAY_INLINE:
      return decode_byte_array(true);
    case TAG_DOUBLE:
      return decode_double();
    case TAG_LARGE_INTEGER:
      return decode_large_integer();
    default:
      // Only diagnose for the inter-process messaging system, where an
      // unhandled tag is a genuine bug. For TISON it just means the input is
      // malformed, which is surfaced to the caller as a thrown exception.
      if (!decoding_tison()) {
        printf("[message decoder: unhandled message tag: %d]\n", tag);
      }
      return mark_malformed();
  }
  return null;
}

void MessageDecoder::deallocate(uint8* message) {
  if (message == null) return;
  // The table of the header lists every block (the encoding is not read).
  const uint32* header = reinterpret_cast<const uint32*>(message);
  uint32 count = header[1];
  uint8* const* blocks = reinterpret_cast<uint8* const*>(message + MESSAGING_HEADER_SIZE);
  for (uint32 i = 0; i < count; i++) {
    free(blocks[i]);
  }
  free(message);
}

Object* MessageDecoder::decode_string(bool inlined) {
  String* result = null;
  if (inlined) {
    word length = read_cardinal();
    if (length == 0 && overflown()) return mark_malformed();
    if (length < 0 || length > remaining()) return mark_malformed();
    // TISON input is untrusted, and the VM relies on strings being valid
    // UTF-8 (the conversions read as many continuation bytes as the
    // first byte announces).
    if (decoding_tison() && !Utils::is_valid_utf_8(&buffer_[cursor_], length)) {
      return mark_malformed();
    }
    result = process_->allocate_string(reinterpret_cast<const char*>(&buffer_[cursor_]), length);
    cursor_ += length;
  } else if (decoding_tison()) {
    return mark_malformed();
  } else {
    uint8* data;
    word length;
    if (!read_block(&data, &length)) return mark_malformed();
    result = process_->object_heap()->allocate_external_string(length, data, true);
    if (result) register_external(result, length + 1);  // Account for '\0'-termination.
  }
  if (result == null) return mark_allocation_failed();
  return result;
}

Object* MessageDecoder::decode_array() {
  word length = read_cardinal();
  if (length == 0 && overflown()) return mark_malformed();
  // Every element needs at least one byte.
  if (length < 0 || length > remaining() || length > Array::max_length_in_process()) {
    return mark_malformed();
  }
  Array* result = process_->object_heap()->allocate_array(length, Smi::zero());
  if (result == null) return mark_allocation_failed();
  for (word i = 0; i < length; i++) {
    Object* inner = decode_any();
    if (!success()) return inner;
    result->at_put(i, inner);
  }
  return result;
}

Object* MessageDecoder::decode_map() {
  word size = read_cardinal();
  if (size == 0 && overflown()) return mark_malformed();
  // Every key and every value needs at least one byte.
  if (size < 0 || size > remaining() / 2 || size > Array::max_length_in_process() / 2) {
    return mark_malformed();
  }
  Instance* result = process_->object_heap()->allocate_instance(program_->map_class_id());
  if (result == null) return mark_allocation_failed();
  if (size == 0) {
    result->at_put(Instance::MAP_SIZE_INDEX, Smi::from(0));
    result->at_put(Instance::MAP_SPACES_LEFT_INDEX, Smi::from(0));
    result->at_put(Instance::MAP_INDEX_INDEX, program_->null_object());
    result->at_put(Instance::MAP_BACKING_INDEX, program_->null_object());
    return result;
  }
  Array* array = process_->object_heap()->allocate_array(size * 2, Smi::zero());
  if (array == null) return mark_allocation_failed();
  // The backing is a list, as in maps made by Toit code, so that the map can
  // grow and compact its backing.
  Instance* backing = process_->object_heap()->allocate_instance(program_->list_class_id());
  if (backing == null) return mark_allocation_failed();
  backing->at_put(Instance::LIST_ARRAY_INDEX, array);
  backing->at_put(Instance::LIST_SIZE_INDEX, Smi::from(size * 2));
  for (word i = 0; i < size * 2; i++) {
    Object* inner = decode_any();
    if (!success()) return inner;
    array->at_put(i, inner);
  }
  result->at_put(Instance::MAP_SIZE_INDEX, Smi::from(size));
  result->at_put(Instance::MAP_SPACES_LEFT_INDEX, Smi::from(0));
  result->at_put(Instance::MAP_INDEX_INDEX, program_->null_object());
  result->at_put(Instance::MAP_BACKING_INDEX, backing);
  return result;
}

Object* MessageDecoder::decode_byte_array(bool inlined) {
  ByteArray* result = null;
  if (inlined) {
    word length = read_cardinal();
    if (length == 0 && overflown()) return mark_malformed();
    if (length < 0 || length > remaining()) return mark_malformed();
    result = process_->allocate_byte_array(length, false);
    if (result != null) {
      ByteArray::Bytes bytes(result);
      memcpy(bytes.address(), &buffer_[cursor_], length);
    }
    cursor_ += length;
  } else if (decoding_tison()) {
    return mark_malformed();
  } else {
    uint8* data;
    word length;
    if (!read_block(&data, &length)) return mark_malformed();
    result = process_->object_heap()->allocate_external_byte_array(length, data, true, false);
    if (result) register_external(result, length);
  }
  if (result == null) return mark_allocation_failed();
  return result;
}

bool MessageDecoder::decode_external_data(void** data, word* length) {
  if (decoding_tison()) return false;
  int tag = read_uint8();
  if (tag == TAG_BYTE_ARRAY || tag == TAG_STRING) {
    // The data is the message's only block, handed to the caller.
    if (block_count_ != 1) return false;
    uint8* block;
    if (!read_block(&block, length)) return false;
    *data = block;
    return true;
  }
  // Inline data: the message has no block (it would be left over).
  if (block_count_ != 0) return false;
  if (tag == TAG_BYTE_ARRAY_INLINE) {
    // As in decode_byte_array: the inline content is in the message.
    word cardinal = read_cardinal();
    if (cardinal < 0 || cardinal > remaining()) {
      mark_malformed();
      return false;
    }
    int encoded_length = *length = cardinal;
    // 'malloc' is allowed to return 'null' if the length is zero.
    // We always want to have a valid pointer, so we allocate at least one byte.
    int malloc_length = Utils::max(1, encoded_length);
    void* copy = malloc(malloc_length);
    if (copy == null) {
      mark_allocation_failed();
      return false;
    }
    memcpy(copy, &buffer_[cursor_], encoded_length);
    *data = copy;
    return true;
  } else if (tag == TAG_STRING_INLINE) {
    word cardinal = read_cardinal();
    if (cardinal < 0 || cardinal > remaining()) {
      mark_malformed();
      return false;
    }
    int encoded_length = *length = cardinal;
    char* copy = unvoid_cast<char*>(malloc(encoded_length + 1));
    if (copy == null) {
      mark_allocation_failed();
      return false;
    }
    memcpy(copy, &buffer_[cursor_], encoded_length);
    copy[encoded_length] = '\0';
    *length = encoded_length;  // Exclude the '\0'.
    *data = copy;
    return true;
  }
  return false;
}

bool MessageDecoder::decode_rpc_request_external(int* id, int* name, void** data, word* length) {
  // An external RPC request is an array consisting of 3 elements,
  // the id, the name and a byte-array.
  if (decoding_tison()) return false;
  int tag = read_uint8();
  if (tag != TAG_ARRAY) return false;
  word array_length = read_cardinal();
  if (array_length != 3) return false;
  tag = read_uint8();
  if (tag != TAG_POSITIVE_SMI) return false;
  *id = read_cardinal();
  if (overflown()) return false;
  tag = read_uint8();
  if (tag != TAG_POSITIVE_SMI) return false;
  *name = read_cardinal();
  if (overflown()) return false;
  return decode_external_data(data, length);
}

Object* MessageDecoder::decode_double() {
  uint64 value = read_uint64();
  if (value == 0 && overflown()) return mark_malformed();
  Double* result = process_->object_heap()->allocate_double(bit_cast<double>(value));
  if (result == null) return mark_allocation_failed();
  return result;
}

Object* MessageDecoder::decode_large_integer() {
  int64 value = read_uint64();
  if (value == 0 && overflown()) return mark_malformed();
  return decode_integer(value);
}

// Integers are canonical: a smi whenever the value is in the smi range of
// this VM, which need not be the encoder's (a large integer of a 32-bit VM
// can be a smi of a 64-bit one).
Object* MessageDecoder::decode_integer(int64 value) {
  if (Smi::is_valid(value)) return Smi::from(static_cast<word>(value));
  LargeInteger* result = process_->object_heap()->allocate_large_integer(value);
  if (result == null) return mark_allocation_failed();
  return result;
}

uword MessageDecoder::read_cardinal() {
  uint64 result = read_cardinal_64();
  // A length or a size never has more bits than a word.
  if (result > UINTPTR_MAX) {
    mark_malformed();
    return 0;
  }
  return static_cast<uword>(result);
}

uint64 MessageDecoder::read_cardinal_64() {
  uint64 result = 0;
  uint8 byte = read_uint8();
  int shift = 0;
  while (byte >= 128) {
    // A cardinal never has more than 64 bits. Longer encodings, and digits
    // with bits beyond them, are malformed (and shifting by 64 or more is
    // undefined).
    uint64 digit = byte - 128;
    if (shift >= 64 || digit > (UINT64_MAX >> shift)) {
      mark_malformed();
      return 0;
    }
    result += digit << shift;
    shift += 7;
    byte = read_uint8();
  }
  if (byte == 0 && overflown()) return 0;
  if (shift >= 64 || byte > (UINT64_MAX >> shift)) {
    mark_malformed();
    return 0;
  }
  result += static_cast<uint64>(byte) << shift;
  return result;
}

uint32 MessageDecoder::read_uint32() {
  uint32 result = 0;
  word cursor = cursor_;
  word next = cursor + sizeof(result);
  if (next <= size_) {
    memcpy(&result, &buffer_[cursor], sizeof(result));
  }
  cursor_ = next;
  return result;
}

uint64 MessageDecoder::read_uint64() {
  uint64 result = 0;
  word cursor = cursor_;
  word next = cursor + sizeof(result);
  if (next <= size_) {
    memcpy(&result, &buffer_[cursor], sizeof(result));
  }
  cursor_ = next;
  return result;
}

bool ExternalSystemMessageHandler::start(int priority) {
  ASSERT(process_ == null);
  Process* process = vm_->scheduler()->run_external(this);
  if (process == null) return false;
  ASSERT(process_ == process);
  if (priority >= 0) set_priority(Utils::min(priority, 0xff));
  return true;
}

int ExternalSystemMessageHandler::pid() const {
  return process_ ? process_->id() : -1;
}

int ExternalSystemMessageHandler::priority() const {
  int pid = this->pid();
  return (pid < 0) ? -1 : vm_->scheduler()->get_priority(pid);
}

bool ExternalSystemMessageHandler::set_priority(uint8 priority) {
  int pid = this->pid();
  return (pid < 0) ? false : vm_->scheduler()->set_priority(pid, priority);
}

message_err_t ExternalSystemMessageHandler::send_(int pid, int type, void* data, word length, bool free_on_failure) {
  // Data of a non-zero length is a block from malloc (include/toit/toit.h):
  // null is refused before anything is encoded, sent or counted (it would
  // make an unusable byte array). Nothing to free.
  if (data == null && length > 0) return MESSAGE_INVALID_DATA;
  word buffer_size = 0;
  unsigned externals = 0;
  { MessageEncoder encoder(null);
    encoder.encode_external_data(data, length);
    buffer_size = encoder.buffer_size();
    externals = encoder.externals_count();
  }

  uint8* buffer = unvoid_cast<uint8*>(malloc(buffer_size));
  if (buffer == null) {
    if (free_on_failure && data != null) free(data);
    return MESSAGE_OOM;
  }
  MessageEncoder encoder(null, buffer, buffer_size, externals);  // Takes over buffer.
  // Takes ownership of the data (but for length 0: no block, see below).
  if (!encoder.encode_external_data(data, length, free_on_failure) || !encoder.finish()) {
    // Data the format can't hold (a length at the size limit or above; an
    // exception too long to inline): the destructor frees the buffer, and
    // the data if free_on_failure. (Both passes encode the same.)
    if (length == 0 && free_on_failure && data != null) free(data);
    return MESSAGE_OOM;
  }

  // Takes over the buffer and neuters the message encoder.
  message_err_t result = send_(pid, type, &encoder, free_on_failure);
  // An empty message has no block (its data may be null, malloc(0)): the
  // data is freed where a block would have been handed over or freed.
  if (length == 0 && data != null && (result == MESSAGE_OK || free_on_failure)) free(data);
  return result;
}

message_err_t ExternalSystemMessageHandler::reply_rpc(int pid,
                                                      int id,
                                                      bool is_exception,
                                                      const char* exception,
                                                      void* data,
                                                      word length,
                                                      bool free_on_failure) {
  // As in send_: null data of a non-zero length is refused.
  if (!is_exception && data == null && length > 0) return MESSAGE_INVALID_DATA;
  word buffer_size = 0;
  unsigned externals = 0;
  { MessageEncoder encoder(null);
    encoder.encode_rpc_reply_external(id, is_exception, exception, data, length, free_on_failure);
    buffer_size = encoder.buffer_size();
    externals = encoder.externals_count();
  }

  uint8* buffer = unvoid_cast<uint8*>(malloc(buffer_size));
  if (buffer == null) {
    if (free_on_failure && !is_exception && data != null) free(data);
    return MESSAGE_OOM;
  }
  MessageEncoder encoder(null, buffer, buffer_size, externals);  // Takes over buffer.
  // Takes ownership of the data (but for length 0: no block, see below).
  if (!encoder.encode_rpc_reply_external(id, is_exception, exception, data, length, free_on_failure) ||
      !encoder.finish()) {
    // Data the format can't hold (a length at the size limit or above; an
    // exception too long to inline): the destructor frees the buffer, and
    // the data if free_on_failure. (Both passes encode the same.)
    if (!is_exception && length == 0 && free_on_failure && data != null) free(data);
    return MESSAGE_OOM;
  }

  int type = SYSTEM_RPC_REPLY;

  // Takes over the buffer and neuters the message encoder.
  message_err_t result = send_(pid, type, &encoder, free_on_failure);
  // An empty reply has no block (its data may be null, malloc(0)): the data
  // is freed where a block would have been handed over or freed.
  if (!is_exception && length == 0 && data != null && (result == MESSAGE_OK || free_on_failure)) free(data);
  return result;
}

message_err_t ExternalSystemMessageHandler::send_(int pid, int type, MessageEncoder* encoder, bool free_on_failure) {
  // Takes over the buffer and neuters the message encoder.
  SystemMessage* system_message = _new SystemMessage(type, process_->group()->id(), process_->id(), encoder);
  if (system_message == null) {
    // No need to free the data or the buffer, since the destructor of the
    // encoder already takes care of that.
    return MESSAGE_OOM;
  }

  // Sending the message can only fail if the pid is invalid or if the
  // receiver's mailbox quota is exhausted.
  message_err_t result = vm_->scheduler()->send_message(pid, system_message, free_on_failure);
  ASSERT(result == MESSAGE_OK || result == MESSAGE_NO_SUCH_RECEIVER || result == MESSAGE_QUOTA_EXCEEDED);
  if (result != MESSAGE_OK && !free_on_failure) {
    system_message->free_data_but_keep_externals();
    delete system_message;
  }
  return result;
}

Interpreter::Result ExternalSystemMessageHandler::run() {
  Process* process = process_;
  while (true) {
    Message* message = process->peek_message();
    if (message == null) {
      return Interpreter::Result(Interpreter::Result::YIELDED);
    }
    if (message->is_system()) {
      SystemMessage* system_message = static_cast<SystemMessage*>(message);
      int pid = system_message->pid();
      int type = system_message->type();

      int id = -1;  // Handle to respond to.
      int name = -1;  // Id of the method to call.
      void* data = null;
      word length = 0;
      MessageDecoder decoder(system_message->data());
      bool success = false;
      if (type == SYSTEM_RPC_REQUEST && supports_rpc_requests()) {
        success = decoder.decode_rpc_request_external(&id, &name, &data, &length);
      } else {
        success = decoder.decode_external_data(&data, &length);
      }
      if (success && length > INT_MAX) {
        abort();
      }

      // If the allocation failed, we ask the process if we should retry the failed
      // allocation. If so, we leave the message in place and try again. Otherwise,
      // we remove it but do not call on_message.
      bool allocation_failed = !success && decoder.allocation_failed();
      if (allocation_failed && on_failed_allocation(length)) continue;

      if (success) {
        system_message->free_data_but_keep_externals();
      }
      process->remove_first_message();
      if (success) {
        if (type == SYSTEM_RPC_REQUEST && supports_rpc_requests()) {
          on_request(pid, id, name, data, length);
        } else {
          on_message(pid, type, data, length);
        }
      }
    }
  }
}

void ExternalSystemMessageHandler::set_process(Process* process) {
  ASSERT(process_ == null);
  process_ = process;
}

void ExternalSystemMessageHandler::collect_garbage(bool try_hard) {
  if (process_) {
    vm_->scheduler()->gc(process_, true, try_hard);
  }
}

namespace {

struct RegisteredExternalMessageHandler {
  const char* id;
  void* user_context;
  toit_msg_cbs_t callbacks;
};

struct RegisteredExternalMessageHandlerList {
  RegisteredExternalMessageHandlerList* next;
  RegisteredExternalMessageHandler registered_handler;
};

RegisteredExternalMessageHandlerList* registered_message_handlers = null;

class ExternalMessageHandler : public ExternalSystemMessageHandler {
 public:
  ExternalMessageHandler(VM* vm, void* user_context, toit_msg_cbs_t callbacks)
      : ExternalSystemMessageHandler(vm)
      , user_context_(user_context)
      , callbacks_(callbacks) {}

  virtual ~ExternalMessageHandler() {
    if (callbacks_.on_removed != null) callbacks_.on_removed(user_context_);
  }

  void on_created() {
    if (!callbacks_.on_created) return;
    callbacks_.on_created(user_context_, as_msg_context());
  }

  void on_message(int pid, int type, void* data, int length) override {
    if (callbacks_.on_message == null) return;
    if (type != SYSTEM_EXTERNAL_NOTIFICATION) return;
    callbacks_.on_message(user_context_, pid, unvoid_cast<uint8_t*>(data), length);
  }

  message_err_t send_with_err(int pid, int type, void* data, word length, bool free_on_failure) {
    return send_(pid, type, data, length, free_on_failure);
  }

  bool supports_rpc_requests() const override { return true; }

  void on_request(int sender, int id, int name, void* data, int length) override {
    if (callbacks_.on_rpc_request == null) return;
    toit_msg_request_handle_t rpc_handle = {
      .sender = sender,
      .request_handle = id,
      .context = as_msg_context()
    };
    callbacks_.on_rpc_request(user_context_, sender, name, rpc_handle, unvoid_cast<uint8_t*>(data), length);
  }

  toit_msg_context_t* as_msg_context() {
    return reinterpret_cast<toit_msg_context_t*>(this);
  }

  bool on_failed_allocation(word length) override {
    collect_garbage(true);
    return true;
  }

 private:
  void* user_context_;
  toit_msg_cbs_t callbacks_;
};

struct IdHandlerEntry {
  const char* id;
  ExternalMessageHandler* handler;
};

}  // anonymous namespace.

static IdHandlerEntry* id_handler_entry_mapping = null;
static int id_handler_entry_mapping_length = 0;

void create_and_start_external_message_handlers(VM* vm) {
  int count = 0;
  for (RegisteredExternalMessageHandlerList* list = registered_message_handlers; list != null; list = list->next) {
    count++;
  }
  if (count == 0) return;

  // Create the mapping from ID to PID.
  id_handler_entry_mapping = unvoid_cast<IdHandlerEntry*>(malloc(count * sizeof(IdHandlerEntry)));
  id_handler_entry_mapping_length = count;
  if (!id_handler_entry_mapping) {
    FATAL("[OOM while creating external message processs]");
  }

  int i = 0;
  for (RegisteredExternalMessageHandlerList* list = registered_message_handlers; list != null; list = list->next) {
    auto registered_handler = list->registered_handler;
    const char* id = registered_handler.id;
    void* user_context = registered_handler.user_context;
    auto cbs = registered_handler.callbacks;
    ExternalMessageHandler* handler = _new ExternalMessageHandler(vm, user_context, cbs);
    if (!handler) {
      FATAL("[OOM while creating external message processs]");
    }
    if (!handler->start()) {
      FATAL("[failed to start external message process]");
    }
    handler->on_created();
    id_handler_entry_mapping[i].id = id;
    id_handler_entry_mapping[i].handler = handler;
    i++;
  }
  // Free the list.
  while (registered_message_handlers != null) {
    RegisteredExternalMessageHandlerList* next = registered_message_handlers->next;
    free(registered_message_handlers);
    registered_message_handlers = next;
  }
}

int pid_for_external_id(String* id) {
  auto c_id = id->as_cstr();
  for (int i = 0; i < id_handler_entry_mapping_length; i++) {
    auto entry = id_handler_entry_mapping[i];
    if (strcmp(c_id, entry.id) == 0) {
      if (entry.handler == null) return -1;
      return entry.handler->pid();
    }
  }
  return -1;
}

}  // namespace toit

extern "C" {

// Functions that are exported through Toit's C API.

toit_err_t toit_msg_add_handler(const char* id,
                                void* user_context,
                                toit_msg_cbs_t cbs) {
  auto old = toit::registered_message_handlers;
  auto list = toit::unvoid_cast<toit::RegisteredExternalMessageHandlerList*>(
      malloc(sizeof(toit::RegisteredExternalMessageHandlerList)));
  if (list == null) return TOIT_ERR_OOM;
  list->next = old;
  list->registered_handler.id = id;
  list->registered_handler.user_context = user_context;
  list->registered_handler.callbacks = cbs;
  toit::registered_message_handlers = list;
  return TOIT_OK;
}

toit_err_t toit_msg_remove_handler(toit_msg_context_t* context) {
  // TODO(florian): this lookup and removal should be protected by a lock.
  for (int i = 0; i < toit::id_handler_entry_mapping_length; i++) {
    auto entry = toit::id_handler_entry_mapping[i];
    if (toit::void_cast(entry.handler) == toit::void_cast(context)) {
      auto handler = entry.handler;
      toit::id_handler_entry_mapping[i].handler = null;
      delete handler;
      return TOIT_OK;
    }
  }
  return TOIT_ERR_NOT_FOUND;
}

static toit_err_t message_err_to_toit_err(toit::message_err_t err) {
  switch (err) {
    case toit::MESSAGE_OK: return TOIT_OK;
    case toit::MESSAGE_OOM: return TOIT_ERR_OOM;
    case toit::MESSAGE_NO_SUCH_RECEIVER: return TOIT_ERR_NO_SUCH_RECEIVER;
    case toit::MESSAGE_PERMISSION_DENIED: return TOIT_ERR_NO_SUCH_RECEIVER;
    case toit::MESSAGE_QUOTA_EXCEEDED: return TOIT_ERR_OOM;
    case toit::MESSAGE_INVALID_DATA: return TOIT_ERR_ERROR;
  }
  UNREACHABLE();
}

toit_err_t toit_msg_notify(toit_msg_context_t* context,
                           int target_pid,
                           uint8_t* data, int length,
                           bool free_on_failure) {
  toit::ExternalThreadScope thread_scope;
  auto handler = reinterpret_cast<toit::ExternalMessageHandler*>(context);
  auto type = toit::SYSTEM_EXTERNAL_NOTIFICATION;
  toit::message_err_t err = handler->send_with_err(target_pid, type, data, length, false);
  if (err == toit::MESSAGE_OOM) {
    toit_gc();
    err = handler->send_with_err(target_pid, type, data, length, false);
  }
  if (free_on_failure && err != toit::MESSAGE_OK) free(data);
  return message_err_to_toit_err(err);
}

toit_err_t toit_msg_request_fail(toit_msg_request_handle_t rpc_handle, const char* error) {
  toit::ExternalThreadScope thread_scope;
  auto handler = reinterpret_cast<toit::ExternalMessageHandler*>(rpc_handle.context);
  toit::message_err_t err = handler->reply_rpc(rpc_handle.sender, rpc_handle.request_handle, true, error, null, 0, false);
  if (err == toit::MESSAGE_OOM) {
    toit_gc();
    err = handler->reply_rpc(rpc_handle.sender, rpc_handle.request_handle, true, error, null, 0, false);
  }
  return message_err_to_toit_err(err);
}

toit_err_t toit_msg_request_reply(toit_msg_request_handle_t rpc_handle, uint8_t* data, int length, bool free_on_failure) {
  toit::ExternalThreadScope thread_scope;
  auto handler = reinterpret_cast<toit::ExternalMessageHandler*>(rpc_handle.context);
  toit::message_err_t err = handler->reply_rpc(rpc_handle.sender, rpc_handle.request_handle, false, null, data, length, false);
  if (err == toit::MESSAGE_OOM) {
    toit_gc();
    err = handler->reply_rpc(rpc_handle.sender, rpc_handle.request_handle, false, null, data, length, false);
  }
  if (free_on_failure && err != toit::MESSAGE_OK) free(data);
  return message_err_to_toit_err(err);
}

// TODO(florian): this isn't really a messaging function. It should probably be somewhere else.
toit_err_t toit_gc() {
  // The caller may be a task the VM did not create (an external service's
  // own task). On a thread that is not a scheduler thread the collection
  // runs on a scheduler thread while this one waits (bounded); on a
  // scheduler thread (the service's callbacks) it runs here.
  toit::ExternalThreadScope thread_scope;
  // Without the memory for a timed wait this thread can't wait for a
  // scheduler thread: it collects nothing (the memory is short then, and
  // a collection on this thread's stack, of unknown size, could overflow
  // it). As when the hand-off times out, a retried allocation finds only
  // the memory freed meanwhile.
  if (toit::OS::prepare_timed_wait()) {
    toit::VM::current()->scheduler()->gc_on_scheduler_thread();
  }
  return TOIT_OK;
}

void* toit_malloc(size_t size) {
  void* ptr = malloc(size);
  if (ptr != NULL) return ptr;
  toit_gc();
  return malloc(size);
}

void* toit_calloc(size_t nmemb, size_t size) {
  void* ptr = calloc(nmemb, size);
  if (ptr != NULL) return ptr;
  toit_gc();
  return calloc(nmemb, size);
}

void* toit_realloc(void* ptr, size_t size) {
  void* new_ptr = realloc(ptr, size);
  if (new_ptr != NULL) return new_ptr;
  toit_gc();
  return realloc(ptr, size);
}

} // Extern C.
