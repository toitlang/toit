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

#pragma once

#include "top.h"
#include "objects.h"
#include "heap.h"
#include "interpreter.h"
#include "snapshot_bundle.h"

namespace toit {

class Message;
class MessageEncoder;
class Process;
class VM;

typedef LinkedFifo<Message> MessageFIFO;

// Keep in sync with constants in messages.toit.
enum message_err_t : int {
  MESSAGE_OK = 0,
  MESSAGE_OOM = 1,
  MESSAGE_NO_SUCH_RECEIVER = 2,
  MESSAGE_PERMISSION_DENIED = 3,  // The sender's policy does not allow the receiver.
  MESSAGE_QUOTA_EXCEEDED = 4,     // A mailbox quota would be exceeded.
  MESSAGE_INVALID_DATA = 5,       // An external handler's data: null with a non-zero length.
};

enum MessageType {
  MESSAGE_INVALID = 0,
  MESSAGE_MONITOR_NOTIFY = 1,
  MESSAGE_PENDING_FINALIZER = 2,
  MESSAGE_SYSTEM = 3,
};

enum MessageFormat {
  MESSAGE_FORMAT_IPC,
  MESSAGE_FORMAT_TISON,
};

// The format of an inter-process message (a malloced buffer; messages never
// leave the device):
//   offset 0: uint32, the length L of the encoding of the value;
//   offset 4: uint32, the number k of out-of-line blocks (at most
//             MESSAGING_ENCODING_MAX_EXTERNALS);
//   offset 8: k pointers, the blocks (malloced copies of strings and byte
//             arrays, transferred external byte arrays), then k uint32s,
//             their content lengths (below MESSAGING_ENCODING_MAX_SIZE);
//   then L bytes: the encoding of the value, in which an out-of-line string
//             or byte array is only its tag: its content is the next block.
// The decoder checks every read against L and every block against k, so it
// reads safely whatever the encoding is. It cannot check that block j is
// written and has the size (a string's: one byte more) and the kind that the
// lengths and the encoding say: only the encoder may make a message. A
// message is freed from its header alone (MessageDecoder::deallocate).
enum {
  MESSAGING_HEADER_SIZE = 8,
  // A smi below 256: a tag and at most two digits.
  MESSAGING_PROCESS_MESSAGE_SIZE = MESSAGING_HEADER_SIZE + 3,

  MESSAGING_ENCODING_MAX_NESTING      = 8,
  // The decoder is more lenient than the encoder, but must bound the
  // recursion: TISON input is untrusted.
  MESSAGING_DECODING_MAX_NESTING      = 64,
  MESSAGING_ENCODING_MAX_EXTERNALS    = 8,
  MESSAGING_ENCODING_MAX_INLINED_SIZE = 128,
  // The largest encoding, out-of-line data included. Shared objects are
  // encoded once per reference, so a small object graph can have a huge
  // encoding; the sizes of the decoder are ints. A 32-bit word must hold
  // the limit plus the few bytes written between two checks (a blob is
  // checked against what is left before it is added).
  MESSAGING_ENCODING_MAX_SIZE         = 0x3fffffff,

  // This constant needs to be kept in sync with the one in lib/core/message_.toit.
  MESSAGING_RESERVED_MESSAGE_TYPES = 64,
};

// The receiver's admission of a decoded message's out-of-line blocks to its
// heap (Process::adopt_external_allocations, from
// MessageDecoder::register_external_allocations).
enum ExternalAdmission {
  // Charged to the heap: the decoded objects are the receiver's.
  EXTERNALS_ADOPTED = 0,
  // The heap's quota has no room for them now: a collection may make room.
  EXTERNALS_NO_ROOM = 1,
  // More than the heap's quota can ever hold (the quota less the page a
  // heap always holds).
  EXTERNALS_NEVER_FIT = 2,
};

// The offset of the encoding in a message with [blocks] out-of-line blocks
// (the header and the table of blocks before it).
inline word messaging_encoding_offset(uword blocks) {
  return MESSAGING_HEADER_SIZE + blocks * (sizeof(uint8*) + sizeof(uint32));
}

// These constants need to be kept in sync with the ones in lib/core/message_.toit.
enum SystemMessageType {
  SYSTEM_TERMINATED = 0,
  SYSTEM_SPAWNED = 1,
  SYSTEM_TRACE = 2,  // Stack traces, histograms, and profiling information.
  SYSTEM_RPC_REQUEST = 3,
  SYSTEM_RPC_REPLY = 4,
  SYSTEM_RPC_CANCEL = 5,
  SYSTEM_RPC_NOTIFY_TERMINATED = 6,
  SYSTEM_RPC_NOTIFY_RESOURCE = 7,
  SYSTEM_EXTERNAL_NOTIFICATION = 8,
};

class Message : public MessageFIFO::Element {
 public:
  virtual ~Message() {}

  virtual MessageType message_type() const = 0;

  bool is_object_notify() const { return message_type() == MESSAGE_MONITOR_NOTIFY; }
  bool is_system() const { return message_type() == MESSAGE_SYSTEM; }
};

class SystemMessage : public Message {
 public:
  // Some system messages that are created from within the VM.
  enum Type {
    TERMINATED = 0,
    SPAWNED = 1,
  };

  // The life-cycle notices. Only the scheduler creates them
  // (Scheduler::new_process_message): the system process trusts them, and
  // without a boot process a TERMINATED notice decides the exit state of
  // the VM. No process may send them, whatever its policy.
  static bool is_scheduler_type(int type) { return type == TERMINATED || type == SPAWNED; }

  SystemMessage(int type, int gid, int pid, uint8* data)
      : type_(type), gid_(gid), pid_(pid), data_(data) {}
  SystemMessage(int type, int gid, int pid, MessageEncoder* encoder);
  SystemMessage(int type, int gid, int pid) : type_(type), gid_(gid), pid_(pid), data_(null) {}
  virtual ~SystemMessage() override { free_data_and_externals(); }

  virtual MessageType message_type() const override { return MESSAGE_SYSTEM; }

  int type() const { return type_; }
  int gid() const { return gid_; }
  int pid() const { return pid_; }
  uint8* data() const { return data_; }

  void set_pid(int pid) { pid_ = pid; }

  // Mailbox accounting. The size is the encoded size including out-of-line
  // data. Messages from messaging-restricted senders also carry the sender's
  // mailbox limits, so the receiver can enforce them even after the sender
  // is gone.
  word size() const { return size_; }
  void set_size(word size) { size_ = size; }
  bool is_restricted() const { return restricted_; }
  word restricted_max_count() const { return restricted_max_count_; }
  word restricted_max_bytes() const { return restricted_max_bytes_; }
  void set_restricted(word max_count, word max_bytes) {
    restricted_ = true;
    restricted_max_count_ = max_count;
    restricted_max_bytes_ = max_bytes;
  }

  // Free the encoded buffer and but keep any external memory areas that it references.
  // This is used after succesfully decoding a message and thus taking ownership of such
  // external areas.
  void free_data_but_keep_externals() {
    free(data_);
    data_ = null;
  }

  // Free the encoded buffer and all the external memory areas that it references.
  void free_data_and_externals();

 private:
  const int type_;
  const int gid_;  // The process group ID this message comes from.
  int pid_;  // The process ID this message comes from.
  uint8* data_;
  word size_ = 0;
  bool restricted_ = false;
  word restricted_max_count_ = 0;
  word restricted_max_bytes_ = 0;
};

// The memory a system message from process_send takes beyond its encoding
// and out-of-line data (MessageEncoder::total_size()), added to its size
// (SystemMessage::size(), what the mailbox byte quotas count), so that
// max_mailbox_bytes bounds the memory queued messages take and not only
// their contents: the SystemMessage, the message header in front of the
// encoding (MESSAGING_HEADER_SIZE), and the headers of the two heap blocks
// (the SystemMessage and the encoded buffer). The devices' allocator
// (cmpctmalloc, third_party/esp-idf/components/heap/third_party/dartino)
// gives a block a two-word header and rounds its size up to 8 bytes: on
// 32-bit targets (a 40-byte SystemMessage) 40 + 8 + 2 x 8 = 64 bytes.
// Hosts take the same two-word estimate per block and round to 16 bytes:
// on 64-bit (a 72-byte SystemMessage) 80 + 8 + 2 x 16 = 120 bytes (glibc:
// a one-word header and 16-byte rounding). Not counted: each
// out-of-line block's table entry and block header (16 bytes on 32-bit
// targets, at most MESSAGING_ENCODING_MAX_EXTERNALS per message).
static const word SYSTEM_MESSAGE_OVERHEAD =
    static_cast<word>((sizeof(SystemMessage) + 2 * sizeof(word) - 1) & ~(2 * sizeof(word) - 1)) +
    MESSAGING_HEADER_SIZE + 2 * (2 * static_cast<word>(sizeof(word)));
// The values docs/sandbox-policy.md ("Mailbox shares") states.
static_assert(sizeof(word) != 4 || SYSTEM_MESSAGE_OVERHEAD == 64, "the 32-bit overhead");
static_assert(sizeof(word) != 8 || SYSTEM_MESSAGE_OVERHEAD == 120, "the 64-bit overhead");

class ObjectNotifyMessage : public Message {
 public:
  explicit ObjectNotifyMessage(ObjectNotifier* notifier)
      : notifier_(notifier)
      , queued_(false) {}

  virtual MessageType message_type() const override { return MESSAGE_MONITOR_NOTIFY; }

  bool is_queued() const { return queued_; }
  ObjectNotifier* object_notifier() const { return notifier_; }

  void mark_queued() {
    queued_ = true;
  }

  bool mark_dequeued() {
    queued_ = false;
    return notifier_ == null;
  }

  bool clear_object_notifier() {
    notifier_ = null;
    return !is_queued();
  }

 private:
  ObjectNotifier* notifier_;
  bool queued_;
};

/**
An encoder runs twice: a size pass (no buffer) computes buffer_size() and
  externals_count(); the write pass gets a buffer of that size and room for
  that many out-of-line blocks, and takes ownership of it.
The write pass checks every write against the buffer: a write that does not
  fit is not made, and finish() then fails. The size pass only measures, so
  the buffer is never overrun, whatever the passes do.
In the write pass allocations are made, pointed to by the encoded message.
  They will be freed by the destructor.  If a message is successfully
  constructed (finish() returned true), take_buffer() should be called so that
  allocations (including the buffer) are not freed by the destructor.  It is
  then the responsibility of the Message's destructor to free memory.
*/
class MessageEncoder {
 public:
  // A size pass.
  explicit MessageEncoder(Process* process)
      : MessageEncoder(process, null, 0, 0, MESSAGE_FORMAT_IPC, false) {}
  // A write pass into the [size] bytes at [buffer] with room for [externals]
  // out-of-line blocks (what the size pass computed). Takes ownership of the
  // buffer.
  MessageEncoder(Process* process, uint8* buffer, word size, unsigned externals)
      : MessageEncoder(process, buffer, size, externals, MESSAGE_FORMAT_IPC, true) {}
  ~MessageEncoder();

  static void encode_process_message(uint8* buffer, uint8 value);

  // The largest encoding of encode_rpc_error_reply with an error of
  // RPC_ERROR_REPLY_MAX_ERROR bytes, and the size of its buffer.
  static const int RPC_ERROR_REPLY_MAX_ERROR = 32;
  static const int RPC_ERROR_REPLY_MAX_SIZE = 16 + RPC_ERROR_REPLY_MAX_ERROR;
  static const int RPC_ERROR_REPLY_MAX_BUFFER = MESSAGING_HEADER_SIZE + RPC_ERROR_REPLY_MAX_SIZE;
  // Encodes the RPC error reply [id, true, error, null] (the form of
  // RpcBroker's exception replies) into a new malloced buffer and stores
  // its encoded size in [size]. [id] must be nonnegative and [error] at most
  // RPC_ERROR_REPLY_MAX_ERROR bytes. Returns null if malloc fails.
  static uint8* encode_rpc_error_reply(int id, const char* error, word* size);

  // The size of the encoding of the value.
  word size() const { return cursor_; }
  // The size of the buffer the write pass needs (the header, the table of
  // out-of-line blocks and the encoding).
  word buffer_size() const {
    return encoding_tison() ? cursor_ : messaging_encoding_offset(externals_count_) + cursor_;
  }
  unsigned externals_count() const { return externals_count_; }
  // The encoded size plus the size of all out-of-line data.
  word total_size() const { return cursor_ + external_bytes_; }
  bool malloc_failed() const { return malloc_failed_; }
  // Whether the encoding failed because it is larger than
  // MESSAGING_ENCODING_MAX_SIZE.
  bool too_large() const { return too_large_; }
  // Limits the encoded size plus the size of all out-of-line data (the
  // message-size quota of a sandboxed sender). The encoder stops as soon as
  // the limit is exceeded. 0 means no limit.
  void set_max_total_size(word max) { max_total_size_ = max; }
  // Whether the encoding failed because of the limit of set_max_total_size.
  bool over_limit() const { return over_limit_; }

  /**
  Some encoders can take over the data pointed to by external
    ByteArrays.  It is also possible that external buffers have
    been malloced, and are pointed at by the encoded message.
  When all encoding is complete and no retryable (allocation) failures have
    been encountered, this should be called.  It neuters the external byte
    arrays and forgets the allocated external buffers, which must now be freed
    by the receiver.
  Also takes ownership of the buffer away.
  */
  uint8* take_buffer();

  // Completes an inter-process message: in the write pass, writes the header
  // after checking that the encoding fit the buffer and filled the table of
  // blocks. Returns false (and the message must not be used) otherwise.
  bool finish();

  bool encode(Object* object) {
    ASSERT(!encoding_tison());
    return encode_any(object) && !is_too_large() && finish();
  }
  bool encode_bytes_external(void* data, word length, bool free_on_failure = true);
  // The data of an external handler's message: a block as
  // encode_bytes_external, or, for length 0, an inline empty byte array (no
  // block: the data, which the C API allows to be null then, stays the
  // caller's).
  bool encode_external_data(void* data, word length, bool free_on_failure = true);
  // If 'is_exception' is true, encodes the string.
  // Otherwise the data and length.
  bool encode_rpc_reply_external(int id,
                                 bool is_exception, const char* exception,
                                 void* data, word length, bool free_on_failure);

#ifndef TOIT_EMBEDDED
  bool encode_arguments(char** argv, int argc);
  bool encode_bundles(SnapshotBundle system, SnapshotBundle application);
#endif

  Object* create_error_object(Process* process);

 protected:
  MessageEncoder(Process* process, uint8* buffer, word size, unsigned externals,
                 MessageFormat format, bool take_ownership_of_buffer);

  bool encoding_for_size() const { return buffer_ == null; }
  bool encoding_tison() const { return format_ == MESSAGE_FORMAT_TISON; }
  unsigned copied_count() const { return copied_count_; }
  // Whether the write pass's encoding fit its buffer.
  bool fits() const { return cursor_ <= capacity_; }

  bool encode_any(Object* object);

  // Checks the size of the encoding so far, and records whether it is too
  // large.
  bool is_too_large() {
    if (total_size() > MESSAGING_ENCODING_MAX_SIZE) too_large_ = true;
    if (max_total_size_ > 0 && cursor_ + external_bytes_ > max_total_size_) over_limit_ = true;
    return too_large_ || over_limit_;
  }

  void write_uint32(uint32 value);
  void write_cardinal(uword value);

 private:
  Process* const process_ = null;
  Program* const program_ = null;
  const MessageFormat format_ = MESSAGE_FORMAT_IPC;

  // The message (the malloced buffer with the header; null in the size pass
  // and for TISON). When encoding has completed, it may be null because
  // someone else has taken responsibility for it and the data it points at.
  uint8* message_ = null;
  bool take_ownership_of_buffer_ = false;
  // The room for out-of-line blocks in the message's table, and the blocks
  // entered.
  unsigned table_size_ = 0;
  unsigned blocks_ = 0;
  // Where the encoding is written, and its room: null and 0 when we're
  // encoding for size. Every write checks the room.
  uint8* buffer_ = null;
  word capacity_ = 0;
  word cursor_ = 0;
  word external_bytes_ = 0;
  int nesting_ = 0;
  int problematic_class_id_ = -1;
  bool nesting_too_deep_ = false;
  bool too_many_externals_ = false;
  bool too_large_ = false;
  bool over_limit_ = false;
  word max_total_size_ = 0;

  bool malloc_failed_ = false;

  // All out-of-line references share the decoder's fixed external table,
  // regardless of whether their memory is copied or transferred.
  unsigned externals_count_ = 0;

  unsigned copied_count_ = 0;
  void* copied_[MESSAGING_ENCODING_MAX_EXTERNALS];

  unsigned transferred_count_ = 0;
  ByteArray* transferred_[MESSAGING_ENCODING_MAX_EXTERNALS];

  void encode_smi(Object* object);
  bool encode_array(Array* object, word from, word to);
  bool encode_byte_array(ByteArray* object);
  bool reserve_external();
  bool encode_copy(Object* object, int tag);
  bool encode_list_slice(Instance* instance);
  bool encode_list(Instance* instance, word from, word to);
  bool encode_map(Instance* instance);

  void write_uint8(uint8 value) {
    if (cursor_ < capacity_) buffer_[cursor_] = value;
    cursor_++;
  }

  void write_uint64(uint64 value);
  void write_bytes(const void* data, word length);
  // An out-of-line block: its tag in the encoding, the block in the table.
  void write_block(uint8 tag, void* data, word length);

  friend class SystemMessage;
};

// Doesn't take ownership of the buffer.
class TisonEncoder : public MessageEncoder {
 public:
  TisonEncoder(Process* process)
      : MessageEncoder(process, null, 0, 0, MESSAGE_FORMAT_TISON, false) {}
  TisonEncoder(Process* process, uint8* buffer, word size, unsigned payload_size)
      : MessageEncoder(process, buffer, size, 0, MESSAGE_FORMAT_TISON, false)
      , payload_size_(payload_size) {
    ASSERT(payload_size > 0);
  }

  ~TisonEncoder() {
    ASSERT(copied_count() == 0);
    ASSERT(externals_count() == 0);
  }

  unsigned payload_size() const { return payload_size_; }

  bool encode(Object* object);

 private:
   unsigned payload_size_ = 0;
};

class MessageDecoder {
 public:
  // A decoder of the inter-process message [message] (the format above) for
  // [process] (not null).
  MessageDecoder(Process* process, const uint8* message);
  // A decoder of the inter-process message [message] without a process: for
  // its external data, or a small integer.
  explicit MessageDecoder(const uint8* message);

  static bool decode_process_message(const uint8* message, int* value);

  // Reads the id of an RPC reply ([id, ...], a nonnegative smi) from the
  // start of the encoding of [message]. Returns false if the encoding
  // doesn't start that way.
  static bool decode_rpc_reply_id(const uint8* message, int* id);

  bool success() const { return status_ == DECODE_SUCCESS; }
  bool allocation_failed() const { return status_ == DECODE_ALLOCATION_FAILED; }
  bool malformed_input() const { return status_ == DECODE_MALFORMED_INPUT; }

  // After a successful decode: charges the out-of-line blocks to the
  // process's heap (Process::adopt_external_allocations), unless the result
  // is not EXTERNALS_ADOPTED; then nothing is charged and the caller gives
  // the blocks back (remove_disposing_finalizers).
  ExternalAdmission register_external_allocations();
  void remove_disposing_finalizers();

  // Decodes the message's value. A success has read every out-of-line block
  // of the message.
  Object* decode();
  bool decode_external_data(void** data, word* length);
  bool decode_rpc_request_external(int* id, int* name, void** data, word* length);

  // Frees the message and every out-of-line block of its table.
  static void deallocate(uint8* message);

 protected:
  MessageDecoder(Process* process, const uint8* buffer, word size, MessageFormat format);

  bool decoding_tison() const { return format_ == MESSAGE_FORMAT_TISON; }
  bool overflown() const { return cursor_ > size_; }
  word remaining() const { return size_ - cursor_; }
  uword externals_count() const { return externals_count_; }

  Object* decode_any();

  Object* mark_malformed() { status_ = DECODE_MALFORMED_INPUT; return null; }
  Object* mark_allocation_failed() { status_ = DECODE_ALLOCATION_FAILED; return null; }

  uword read_cardinal();
  uint64 read_cardinal_64();
  uint32 read_uint32();

 private:
  enum Status {
    DECODE_SUCCESS,
    DECODE_ALLOCATION_FAILED,
    DECODE_MALFORMED_INPUT,
  };

  Process* const process_ = null;
  Program* const program_ = null;
  // The encoding and its length (for IPC: after the message's header).
  const uint8* buffer_ = null;
  word size_ = 0;
  const MessageFormat format_ = MESSAGE_FORMAT_IPC;

  word cursor_ = 0;
  int nesting_ = 0;
  Status status_ = DECODE_SUCCESS;

  // The message's out-of-line blocks (IPC): the table of the header, its
  // length, and the blocks read so far.
  uint8* const* block_data_ = null;
  const uint32* block_lengths_ = null;
  unsigned block_count_ = 0;
  unsigned blocks_read_ = 0;

  unsigned externals_count_ = 0;
  HeapObject* externals_[MESSAGING_ENCODING_MAX_EXTERNALS];
  word externals_sizes_[MESSAGING_ENCODING_MAX_EXTERNALS];

  void register_external(HeapObject* object, word length);
  // Reads the header of the inter-process message [message] (the format).
  void read_header(const uint8* message);
  // The next out-of-line block, or false when the message has none left or
  // its length is not that of a content.
  bool read_block(uint8** data, word* length);

  Object* decode_string(bool inlined);
  Object* decode_array();
  Object* decode_map();
  Object* decode_byte_array(bool inlined);
  Object* decode_double();
  Object* decode_large_integer();
  Object* decode_integer(int64 value);

  uint8 read_uint8() {
    word cursor = cursor_++;
    return (cursor < size_) ? buffer_[cursor] : 0;
  }

  uint64 read_uint64();
};

class TisonDecoder : public MessageDecoder {
 public:
  TisonDecoder(Process* process, const uint8* buffer, word length)
      : MessageDecoder(process, buffer, length, MESSAGE_FORMAT_TISON) {}

  ~TisonDecoder() {
    ASSERT(externals_count() == 0);
  }

  Object* decode();
};

class ExternalSystemMessageHandler : private ProcessRunner {
 public:
  ExternalSystemMessageHandler(VM* vm) : vm_(vm), process_(null) {}

  // Try to start the messaging handler. Returns true if successful and false
  // if starting it failed due to lack of memory.
  bool start(int priority = -1);

  // Get the process id for this message handler. Returns -1 if the process
  // hasn't been started.
  int pid() const;

  // Get the priority for this message handler. Returns -1 if the process
  // hasn't been started.
  int priority() const;

  // Set the priority of this message handler. Returns true if successful and
  // false if the process hasn't been started yet.
  bool set_priority(uint8 priority);

  // Callback for received messages.
  virtual void on_message(int sender, int type, void* data, int length) = 0;

  // Callback for received requests.
  virtual void on_request(int sender, int id, int name, void* data, int length) {
    FATAL("on_request on message handler that doesn't support it");
  }

  virtual bool supports_rpc_requests() const { return false; }

  // Send a message to a specified pid, using Scheduler::send_message. Returns
  // true if the data was sent or false if an error occurred. The data is
  // assumed to be a malloced message. If free_on_failure is true, the data is
  // always freed even on failures; otherwise, only messages that are
  // succesfully sent are taken over by the receiver and must not be touched or
  // deallocated by the sender.
  bool send(int pid, int type, void* data, word length, bool free_on_failure = false) {
    return send_(pid, type, data, length, free_on_failure) == MESSAGE_OK;
  }

  // Send a message to the specified pid, using Scheduler::send_message.
  //
  // If 'is_exception' is true, then only the exception is used, and 'data',
  // 'length', and 'free_on_failure' is completely ignored.
  // Otherwise, the data is used as reply. See 'send' for information on
  // 'data', and 'free_on_failure'.
  message_err_t reply_rpc(int pid, int id,
                          bool is_exception, const char* exception,
                          void* data, word length, bool free_on_failure);

  // Support for handling failed allocations. Return true from the callback
  // if you have cleaned up and want to retry the allocation. Returning false
  // causes the message to be discarded.
  virtual bool on_failed_allocation(word length) { return false; }

  // Try collecting garbage. If asked to try hard, the system will preempt running
  // processes and get them to stop before garbage collecting their heaps.
  void collect_garbage(bool try_hard);

 protected:
  // Send a message to a specific pid, using Scheduler::send_message.
  // Returns the message_err_t code. Otherwise this is the same as 'send'.
  //
  // The data is assumed to be a malloced message. If free_on_failure is true, the data is
  // always freed even on failures; otherwise, only messages that are
  // succesfully sent are taken over by the receiver and must not be touched or
  // deallocated by the sender.
  message_err_t send_(int pid, int type, void* data, word length, bool free_on_failure);

 private:
  VM* vm_;
  Process* process_;

  // Called by the scheduler.
  virtual Interpreter::Result run() override;
  virtual void set_process(Process* process) override;

  message_err_t send_(int pid, int type, MessageEncoder* encoder, bool free_on_failure);
};

/// Creates and starts all external processes.
/// This function must be called early (before Toit programs are started), and
/// assumes that memory allocations don't fail.
void create_and_start_external_message_handlers(VM* vm);

/// Returns the pid for the given external id.
/// If the id is unknown returns -1.
int pid_for_external_id(String* id);

}  // namespace toit
