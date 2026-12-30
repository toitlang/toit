// Copyright (C) 2026 Toit contributors.

#include "prelude.h"
#ifdef CXXV_ESP32_CONFIG
#include "device_esp32.h"
#endif
// What the encoder's destructor frees (run.sh process_send_model).
void cxxv_release_buffer(void* data);
#define private public
#include "process.cc"
#include "process_group.cc"
#include "primitive_policy.cc"
#include "primitive.cc"
#undef private
#include "oom_clean.h"
#include "card_clause.h"

// The retry rule (oom_clean.h, CONTRACTS.toml [prim_retry]): an
// out-of-memory result (the message buffer's or the SystemMessage's
// allocation failed) leaves the state as it was: no message published (the
// encoder's take_buffer, which neuters the transferred byte arrays and
// clears their finalizers, not called) or delivered, the buffer the call
// obtained released again, the sender process and its group unchanged,
// the argument slots preserved. The encoding passes keep the heap
// unchanged by the VeriFast proof of the encoder (MessageEncoder_encode:
// `[f]heap(objs, H)` in and out, encoder/message_encoder.render), which is
// why encode_any is stubbed here.

using namespace toit;
extern VM vm;
extern Scheduler scheduler;
VM* VM::current_ = &vm;
static Process* sender;
static Object* payload;
static Object* size_error_value;
static Object* write_error_value;
static int pid, message_type, boot;
static bool admitted, size_ok, write_ok, buffer_ok, message_ok;
static bool size_hit_quota;
static word bytes, external_bytes;
static unsigned externals;
static unsigned passes, allocations, publications, deliveries, errors, boot_reads;
static message_err_t delivery_result;
// The message buffer: room for the header and the largest table (the
// encoding itself is never written by the stubbed encode_any).
static uint8 buffer_identity[MESSAGING_HEADER_SIZE + MESSAGING_ENCODING_MAX_EXTERNALS * (sizeof(uint8*) + sizeof(uint32))];

int Scheduler::next_process_id() { return 17; }
int Scheduler::boot_process_id() {
  CXXV_ASSERT(this == &scheduler && sender->policy()->restricts_messaging() && message_type == SYSTEM_TRACE && pid >= 0,
              "look up the boot pid only for restricted direct trace messages");
  ++boot_reads;
  return boot;
}

#include "process_send_constructors.inc"
// The encoder's own destructor (src/messaging.cc's body, in the class: see
// run.sh process_send_model) frees the copied blocks (none in this model)
// and the message buffer it still owns.
static unsigned releases;
void cxxv_release_buffer(void* data) {
  if (data == nullptr) return;
  CXXV_ASSERT(data == buffer_identity && allocations == 1 && releases == 0, "release only the obtained buffer, once");
  ++releases;
}

bool MessageEncoder::encode_any(Object* object) {
  CXXV_ASSERT(admitted && object == payload && process_ == sender && format_ == MESSAGE_FORMAT_IPC,
              "both encoding passes receive the authorized sender and original payload");
  bool sizing = passes == 0;
  CXXV_ASSERT(passes < 2 && (sizing ? message_ == nullptr && buffer_ == nullptr :
                                      message_ == buffer_identity && table_size_ == externals &&
                                      buffer_ == buffer_identity + messaging_encoding_offset(externals) &&
                                      capacity_ == bytes && allocations == 1),
              "size first and write only into the allocated buffer, after its header and table");
  CXXV_ASSERT(max_total_size_ == (sizing ? sender->policy()->quotas().max_message_bytes : 0),
              "apply the sender's quota during the size pass");
  ++passes;
  cursor_ = bytes;
  external_bytes_ = external_bytes;
  // The size pass reserves the blocks; the write pass enters them.
  if (sizing) externals_count_ = externals; else blocks_ = table_size_;
  if (sizing && !size_ok && size_hit_quota) over_limit_ = true;
  return sizing ? size_ok : write_ok;
}

Object* MessageEncoder::create_error_object(Process* process) {
  CXXV_ASSERT(process == sender && (passes == 1 || passes == 2), "obtain an encoding error from the failing pass");
  CXXV_ASSERT(message_ == (passes == 1 ? nullptr : buffer_identity), "consult the encoder for the failing pass");
  ++errors;
  return passes == 1 ? size_error_value : write_error_value;
}

static void* allocate_buffer(size_t size) {
  CXXV_ASSERT(passes == 1 && allocations == 0 && size == static_cast<size_t>(messaging_encoding_offset(externals) + bytes),
              "allocate exactly the header, the table and the in-buffer bytes after sizing");
  ++allocations;
  return buffer_ok ? buffer_identity : nullptr;
}

uint8* MessageEncoder::take_buffer() {
  CXXV_ASSERT(passes == 2 && write_ok && message_ == buffer_identity, "publish only a successfully encoded and finished message");
  uint32 header[2];
  memcpy(header, message_, sizeof(header));
  CXXV_ASSERT(header[0] == static_cast<uint32>(bytes) && header[1] == externals, "finish wrote the header: the encoding and the blocks");
  uint8* result = message_;
  message_ = nullptr;
  buffer_ = nullptr;
  ++publications;
  return result;
}

static unsigned floor_collections;

// The collection of the idle processes after a refused send (asked for by
// every refusal; the scheduler decides whether one is due).
void Scheduler::collect_idle_for_floor() {
  CXXV_ASSERT(this == &scheduler && deliveries == 1 && delivery_result == MESSAGE_QUOTA_EXCEEDED && floor_collections == 0,
              "ask for the floor collection once, only after a refused delivery");
  ++floor_collections;
}

message_err_t Scheduler::send_message_from(Process* process, int target, SystemMessage* message) {
  const auto& quotas = sender->policy()->quotas();
  CXXV_ASSERT(this == &scheduler && process == sender && target == pid && publications == 1 && deliveries == 0,
              "deliver the published message once to the requested pid");
  CXXV_ASSERT(message->type() == message_type && message->gid() == sender->group()->id() &&
              message->pid() == sender->id() && message->data() == buffer_identity && message->size() == bytes + external_bytes + SYSTEM_MESSAGE_OVERHEAD,
              "deliver the sender identity, message type and total mailbox charge");
  CXXV_ASSERT(message->is_restricted() == sender->policy()->restricts_messaging() &&
              (!message->is_restricted() || (message->restricted_max_count() == quotas.max_mailbox_messages &&
                                             message->restricted_max_bytes() == quotas.max_mailbox_bytes)),
              "propagate both mailbox limits for restricted senders");
  ++deliveries;
  return delivery_result;
}

namespace toit {
// Preserve the native new-expression on success and exercise its null result.
#undef _new
#define _new !message_ok ? nullptr : new
#define malloc allocate_buffer
#include "process_send.inc"
#undef malloc
#undef _new
}

static Object* failure(int index) {
  return reinterpret_cast<Object*>((static_cast<uword>(index) << Error::ERROR_SHIFT) | Error::ERROR_TAG);
}

struct IntArgument {
  Object* object;
  int error;
  int value;
};

// A heap argument is three words: a large integer, an instance, a string
// or a byte array (any of them can be a program-heap object; the words
// after the header are its payload, fields or length and content, of any
// value), compared with a snapshot after the call (the read-only clause,
// bytes included); an access past the three words is a pointer violation.
static IntArgument argument(uword* object) {
  word value = nondet_word();
  CXXV_ASSUME(Smi::is_valid(value));
  if (nondet_bool()) return {Smi::from(value), value < INT_MIN || value > INT_MAX ? Program::OUT_OF_RANGE_INDEX : -1,
                            static_cast<int>(value)};
  int tag = nondet_int();
  CXXV_ASSUME(tag == LARGE_INTEGER_TAG || tag == INSTANCE_TAG || tag == STRING_TAG || tag == BYTE_ARRAY_TAG);
  object[0] = 2 * tag;
  object[1] = nondet_ulong();
  object[2] = nondet_ulong();
  return {HeapObject::from_address(reinterpret_cast<uword>(object)),
          tag == LARGE_INTEGER_TAG ? Program::OUT_OF_RANGE_INDEX : Program::WRONG_OBJECT_TYPE_INDEX, 0};
}

int main() {
#ifdef CXXV_ESP32_CONFIG
  // The ESP32 configuration (ILP32-esp32, device_esp32.h): the floor
  // settings are the Kconfig values (H-KCFG), the free system heap is
  // heap_caps_get_free_size's (H-CAPS); no simulated system heap.
  cxxv_esp32_setup();
#endif
  static_assert(WORD_BIT_SIZE == CXXV_WORD_BITS, "target word width");
  vm.scheduler_ = &scheduler;
  PrimitivePolicy policy;
  bool restricted = nondet_bool();
  policy.kind_ = restricted ? PrimitivePolicy::UNTRUSTED : PrimitivePolicy::TRUSTED;
  word quota = nondet_word();
  CXXV_ASSUME(quota >= 0);
  policy.quotas_.max_message_bytes = quota;
  policy.quotas_.max_mailbox_messages = nondet_word();
  policy.quotas_.max_mailbox_bytes = nondet_word();
  auto* group = new ProcessGroup(9, nullptr, nullptr, &policy);
  CXXV_ASSUME(group != nullptr);
  sender = new Process(static_cast<ProcessRunner*>(nullptr), group, nullptr);
  CXXV_ASSUME(sender != nullptr);
  uword yes = 0, no = 0, pid_object[3], type_object[3];
  sender->true_object_ = HeapObject::from_address(reinterpret_cast<uword>(&yes));
  sender->false_object_ = HeapObject::from_address(reinterpret_cast<uword>(&no));
  auto target = argument(pid_object);
  auto type = argument(type_object);
  pid = target.value;
  message_type = type.value;
  boot = nondet_int();
  bool permitted_type = message_type >= MESSAGING_RESERVED_MESSAGE_TYPES || message_type == SYSTEM_TRACE ||
      message_type == SYSTEM_RPC_REQUEST || message_type == SYSTEM_RPC_REPLY || message_type == SYSTEM_RPC_CANCEL ||
      message_type == SYSTEM_RPC_NOTIFY_RESOURCE;
  bool direct_trace = restricted && message_type == SYSTEM_TRACE && pid >= 0;
  int arg_error = target.error >= 0 ? target.error : type.error;
  admitted = arg_error < 0 && (!restricted || permitted_type) && (!direct_trace || pid == boot);
  bytes = nondet_word();
  external_bytes = nondet_word();
  externals = nondet_uint();
  CXXV_ASSUME(bytes >= 0 && external_bytes >= 0 && external_bytes <= INTPTR_MAX - bytes &&
              externals <= MESSAGING_ENCODING_MAX_EXTERNALS && bytes <= INTPTR_MAX - messaging_encoding_offset(externals));
  word total = bytes + external_bytes;
  bool exceeds_quota = quota > 0 && total > quota;
  size_hit_quota = exceeds_quota && nondet_bool();
  size_ok = nondet_bool();
  write_ok = nondet_bool();
  buffer_ok = nondet_bool();
  message_ok = nondet_bool();
  int status = nondet_int();
  CXXV_ASSUME(status >= MESSAGE_OK && status <= MESSAGE_QUOTA_EXCEEDED);
  delivery_result = static_cast<message_err_t>(status);
  // Error creation can also return an allocated error. Forward its bits unchanged.
  size_error_value = reinterpret_cast<Object*>(nondet_ulong() | Error::ERROR_TAG);
  write_error_value = reinterpret_cast<Object*>(nondet_ulong() | Error::ERROR_TAG);
  payload = reinterpret_cast<Object*>(nondet_ulong());
  Object* args[] = {payload, type.object, target.object};
  // The read-only clause: the pid and type arguments can be program-heap
  // objects (a large integer, an instance, a string or a byte array of the
  // image), compared with their payload, field or content words. The
  // payload goes to the encoder only, which reads it
  // (MessageEncoder::encode: `[f]heap(objs, H)` in and out; the heap holds
  // the bodies of the program heap's strings and byte arrays at half, so
  // it cannot write their bytes either) and transfers only byte arrays
  // with an active finalizer, which no program-heap object has (the image
  // check refuses the bit, R_FINALIZER; add_finalizer leaves program-heap
  // keys alone; byte-array-ownership: transfer exactly with the bit).
  cxxv::Snapshot<sizeof(pid_object)> pid_before(pid_object);
  cxxv::Snapshot<sizeof(type_object)> type_before(type_object);
  cxxv::Snapshot<sizeof(Process)> sender_before(sender);
  cxxv::Snapshot<sizeof(ProcessGroup)> group_before(group);
  Object* result = primitive_process_send(sender, args + 2);
  CXXV_RO_KEPT(pid_before.same() && type_before.same(), "the pid and type arguments are unchanged");
  // The card clause (card_clause.h; for the generational collector): an
  // object of the heap before the call keeps its words or holds no reference
  // (a byte array); the job gives no card table, so a card byte the
  // primitive wrote would be a pointer violation (none is cleared).
  CXXV_CARD(pid_before.same() && type_before.same(), "the pid and type arguments keep their words");
  if (cxxv::is_oom_result(result)) {
    CXXV_OOM_CLEAN(publications == 0 && deliveries == 0, "no message published or delivered, no byte array neutered");
    CXXV_OOM_CLEAN(releases == static_cast<unsigned>(allocations == 1 && buffer_ok), "the obtained message buffer is released");
    CXXV_OOM_CLEAN(sender_before.same() && group_before.same(), "the sender process and its group are unchanged");
    CXXV_OOM_CLEAN(args[0] == payload && args[1] == type.object && args[2] == target.object, "the argument slots are unchanged");
  }
  CXXV_ASSERT(args[0] == payload && args[1] == type.object && args[2] == target.object, "preserve all caller argument slots");
  bool over = size_ok ? exceeds_quota : size_hit_quota;
  bool size_error = !size_ok || total > MESSAGING_ENCODING_MAX_SIZE;
  bool allocate = admitted && !size_error && !over;
  bool write = allocate && buffer_ok;
  // The life-cycle notices (upstream #3398) are refused after the encoding,
  // before the message is made: the encoder frees the buffer.
  bool lifecycle = message_type == SystemMessage::TERMINATED || message_type == SystemMessage::SPAWNED;
  bool send = write && write_ok && !lifecycle && message_ok;
  Object* expected;
  if (arg_error >= 0) expected = failure(arg_error);
  else if (!admitted) expected = failure(Program::PERMISSION_DENIED_INDEX);
  else if (over) expected = failure(Program::QUOTA_EXCEEDED_INDEX);
  else if (size_error) expected = size_error_value;
  else if (!buffer_ok) expected = failure(Program::MALLOC_FAILED_INDEX);
  else if (!write_ok) expected = write_error_value;
  else if (lifecycle) expected = failure(Program::PERMISSION_DENIED_INDEX);
  else if (!message_ok) expected = failure(Program::MALLOC_FAILED_INDEX);
  else if (status == MESSAGE_PERMISSION_DENIED) expected = failure(Program::PERMISSION_DENIED_INDEX);
  else if (restricted && status == MESSAGE_QUOTA_EXCEEDED) expected = failure(Program::QUOTA_EXCEEDED_INDEX);
  else expected = status == MESSAGE_OK ? sender->true_object() : sender->false_object();
  CXXV_ASSERT(reinterpret_cast<uword>(result) == reinterpret_cast<uword>(expected), "return the exact value or tagged error");
  CXXV_ASSERT(!lifecycle || publications == 0, "publish no life-cycle notice (TERMINATED, SPAWNED) from a sender");
  CXXV_ASSERT(passes == static_cast<unsigned>(admitted) + write && allocations == allocate &&
              publications == send && deliveries == send, "execute exactly the permitted stages");
  CXXV_ASSERT(floor_collections == (send && status == MESSAGE_QUOTA_EXCEEDED), "ask for the floor collection after each refused delivery");
  CXXV_ASSERT(boot_reads == (arg_error < 0 && direct_trace) &&
              errors == ((admitted && size_error && !over) || (write && !write_ok)), "perform only required identity and error lookups");
}
