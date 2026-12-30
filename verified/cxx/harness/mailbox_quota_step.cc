// Copyright (C) 2026 Toit contributors.

// The mailbox quotas over every sequence of mailbox operations, by
// induction (docs/sandbox-guarantee.md, "Messages: bounded mailbox").
//
// The invariant of a receiver's mailbox (mailbox_quota.h):
//   * its counters are the charges of the queued messages: mailbox_count_
//     and mailbox_bytes_ the number and the sizes of the system messages,
//     the share of each messaging-restricted sender group (shares_, one
//     SenderShare per group with queued messages, here gids 1 and 2) those
//     of the group's messages, restricted_count_ and restricted_bytes_
//     those of all restricted messages (of gid 1, 2 and, behind the head,
//     of further groups whose shares are left out, mailbox_quota.h); every
//     queued system message has a nonnegative size (`charges_of`,
//     `charges_ok`, `shares_ok`);
//   * each share is within its group's quotas: at most qc messages and qb
//     bytes, where every restricted message carries quotas 0 < max_count
//     <= qc, 0 < max_bytes <= qb (the hypothesis: process_send sets them
//     from the sender's policy, whose untrusted defaults are positive), and
//     at most the receiver's quotas where it has them (`quota_ok`);
//   * all restricted messages together are within the receiver's quotas
//     times RECEIVER_FACTOR - 1, when the quota is positive and that bound
//     representable (`aggregate_ok`): a quarter of the mailbox stays for
//     trusted senders;
//   * the whole mailbox is within the receiver's quotas times
//     RECEIVER_FACTOR plus the error replies' allowance, when the quota is
//     positive and that bound representable (`total_ok`): at most
//     max_mailbox_messages * 4 + 8 messages and max_mailbox_bytes * 4 +
//     8 * RPC_ERROR_REPLY_MAX_SIZE bytes.
// It holds for the empty mailbox of a new process (process.h initializes
// the counters to 0; mailbox_quota_run checks the first operations from
// there). This job is the inductive step: from any mailbox that satisfies
// it (a head message, then any number of messages summarized by their
// charges `rest`: the operations look only at the head and the tail),
// each public operation keeps it:
//   * Process::_append_message(SystemMessage*, reply_to): a system
//     message from a sender (Scheduler::send_message_from; a request with
//     a reply grant), with its refusal paths;
//   * Process::_append_message(Message*): an object notification, or a
//     system message without a reply grant;
//   * Process::remove_first_message().
// Nothing else changes the counters or the FIFO (src/process.cc). With
// CXXV_REPLY_NOTICE the operation is a reply (with a decodable id) to a
// sandbox: its refusal queues an error reply (queue_reply_notice_locked,
// the VM's encoder) or ends the sandbox (lose_reply_locked). The sizes
// and quotas are symbolic; the receiver's policy (trusted or a sandbox),
// quotas, sandbox heap floor and grants as in mailbox_delivery.
//
// One job per operation (CXXV_STEP_OPERATION: 0, 1 or 2; run.sh's
// mailbox-quota-step-append, -notify and -remove): the three jobs together
// check what one job with a symbolic operation checks. The operation is
// chosen in one place, `operation` in main, after the mailbox before and
// all other inputs are chosen; nothing before that line depends on it.
// After it, `operation` is read only by the branch that runs the operation
// (== 0, == 1, else) and by the computation of the mailbox after (!= 0 &&
// != 1, the same partition): every value outside 0 and 1 runs the same
// path as 2. So the paths of the symbolic job are exactly the union of the
// paths with operation fixed to 0, 1 and 2, with the same assertions and
// the same unwinding bound, and a case split on the operation drops none
// of them. A violation found by the symbolic job has an operation, and the
// job of that operation finds it. Without CXXV_STEP_OPERATION (and without
// CXXV_REPLY_NOTICE) the operation is symbolic, as in the one job of
// before. Each split is smaller for the solver: the other operations'
// code is not in its formula.

#include "prelude.h"
#ifdef CXXV_ESP32_CONFIG
#include "device_esp32.h"
#endif
#define private public
#define protected public
#include "process.cc"
#include "process_group.cc"
#ifndef CXXV_REPLY_NOTICE
#include "messaging.cc"
#endif
#undef protected
#undef private

using namespace toit;

extern VM vm;
extern Scheduler scheduler;
VM* VM::current_ = &vm;
extern Mutex mailbox_mutex;
Mutex* OS::process_mutex_ = &mailbox_mutex;
// The links after the head message: any.
extern MessageFIFO::Element* arbitrary_link();

// The locking is mailbox_delivery's and mailbox_removal's subject.
void Locker::enter() {}
void Locker::leave() {}

#ifdef CXXV_REPLY_NOTICE
// The error reply's encoding and the reply id's decoding (src/messaging.cc),
// by their contracts: the HYPOTHESIS of this job (ESBMC does not run the
// MessageEncoder's delegating constructors, so the real bodies leave its
// counters unconstrained; process_send works around it the same way).
// encode_rpc_error_reply returns null (malloc failed) or a buffer of an
// encoding of at most RPC_ERROR_REPLY_MAX_SIZE bytes (messaging.cc asserts
// it, ASSERT(encoder.size() <= RPC_ERROR_REPLY_MAX_SIZE), for its fixed
// fields, an id below 2^31 and an error of at most 32 bytes);
// decode_rpc_reply_id finds a nonnegative id or fails. The constructor
// and the destructor's release are messaging.cc's (the release frees
// nothing here: the data is the model's).
static uint8 encoded_reply[MESSAGING_HEADER_SIZE + MessageEncoder::RPC_ERROR_REPLY_MAX_SIZE];
uint8* MessageEncoder::encode_rpc_error_reply(int id, const char* error, word* size) {
  if (nondet_bool()) return null;
  word encoded = nondet_word();
  CXXV_ASSUME(0 <= encoded && encoded <= RPC_ERROR_REPLY_MAX_SIZE);
  *size = encoded;
  return encoded_reply;
}
bool MessageDecoder::decode_rpc_reply_id(const uint8* message, int* id) {
  if (nondet_bool()) return false;
  int value = nondet_int();
  CXXV_ASSUME(value >= 0);
  *id = value;
  return true;
}
void SystemMessage::free_data_and_externals() { data_ = null; }
#endif

#include "mailbox_quota.h"

// A queued message: an object notification, or a system message of
// nonnegative size, restricted or not.
static Message* queued_message() {
  if (nondet_bool()) {
    auto* notify = notify_message();
    notify->mark_queued();
    return notify;
  }
  auto* system = new SystemMessage(SYSTEM_RPC_REQUEST, nondet_bool() ? 1 : 2, 2, static_cast<uint8*>(nullptr));
  CXXV_ASSUME(system != nullptr);
  word size = nondet_word();
  CXXV_ASSUME(size >= 0);
  system->set_size(size);
  if (nondet_bool()) system->set_restricted(nondet_word(), nondet_word());
  return system;
}

int main() {
#ifdef CXXV_ESP32_CONFIG
  // The ESP32 configuration (ILP32-esp32, device_esp32.h): the floor
  // settings are the Kconfig values (H-KCFG), the free system heap is
  // heap_caps_get_free_size's (H-CAPS); no simulated system heap.
  cxxv_esp32_setup();
#endif
  static_assert(WORD_BIT_SIZE == CXXV_WORD_BITS, "counter width");
  PrimitivePolicy policy;
  vm.scheduler_ = &scheduler;
  auto* group = new ProcessGroup(1, nullptr, nullptr, &policy);
  CXXV_ASSUME(group != nullptr);
  auto* process = new Process(static_cast<ProcessRunner*>(nullptr), group, nullptr);
  CXXV_ASSUME(process != nullptr);
  Process& receiver = *process;
  word count_quota = nondet_word(), bytes_quota = nondet_word();
  policy.quotas_.max_mailbox_messages = count_quota;
  policy.quotas_.max_mailbox_bytes = bytes_quota;
#ifdef CXXV_REPLY_NOTICE
  policy.kind_ = PrimitivePolicy::UNTRUSTED;
#else
  policy.kind_ = nondet_bool() ? PrimitivePolicy::UNTRUSTED : PrimitivePolicy::TRUSTED;
#endif
  // The sandbox heap floor (host: on the simulated system heap, which
  // starts empty here: its charges are mailbox_delivery's subject).
  // The ESP32 configuration: the Kconfig floor and heap_caps's free size
  // (main's cxxv_esp32_setup).
#ifndef CXXV_ESP32_CONFIG
  Flags::sandbox_heap_floor = nondet_int();
  Flags::sandbox_system_heap = nondet_int();
  simulated_sandbox_bytes = 0;
#endif
  int capacity = nondet_int(), grants = nondet_int();
  CXXV_ASSUME(0 <= grants && grants <= capacity && capacity <= 2);
  policy.quotas_.max_send_grants = capacity;
  int grants_storage[2] = {13, 17};
  group->grants_ = (grants != 0 || nondet_bool()) ? grants_storage : nullptr;
  group->grants_count_ = grants;
  // The bounds of the restricted messages' quotas (the hypothesis).
  word qc = nondet_word(), qb = nondet_word();
  CXXV_ASSUME(qc > 0 && qb > 0);

  // The mailbox before: empty, or a head message, followed by any number
  // of messages (charges `rest`) whose last one is the tail.
  receiver.messages_.anchor_.next_ = nullptr;
  receiver.messages_.tail_ = &receiver.messages_.anchor_;
  bool empty = nondet_bool();
  Message* head = nullptr;
  Charges rest = no_charges();
  ObjectNotifyMessage last(nullptr);
  if (!empty) {
    head = queued_message();
    receiver.messages_.append(head);
    if (nondet_bool()) {
      rest.count = nondet_word();
      rest.bytes = nondet_word();
      for (int k = 0; k < SHARE_GIDS; k++) {
        rest.share_count[k] = nondet_word();
        rest.share_bytes[k] = nondet_word();
      }
      // The restricted total of the rest: its shares of gid 1 and 2 and
      // any number of messages of further groups.
      rest.restricted_count = nondet_word();
      rest.restricted_bytes = nondet_word();
      CXXV_ASSUME(charges_ok(rest));
      last.mark_queued();
      head->next_ = arbitrary_link();
      receiver.messages_.tail_ = &last;
    }
  }
  Charges head_charges = charges_of(head);
  CXXV_ASSUME(sum_fits(head_charges, rest));
  Charges before = sum(head_charges, rest);
  CXXV_ASSUME(quota_ok(before, qc, qb, count_quota, bytes_quota) && aggregate_ok(before, count_quota, bytes_quota) &&
              total_ok(before, count_quota, bytes_quota));
  receiver.mailbox_count_ = before.count;
  receiver.mailbox_bytes_ = before.bytes;
  install_shares(receiver, before);

  // One operation.
  MessageFIFO::Element* old_tail = receiver.messages_.tail_;
  // The only choice of the operation (the header: the case split).
#ifdef CXXV_STEP_OPERATION
  static_assert(0 <= CXXV_STEP_OPERATION && CXXV_STEP_OPERATION <= 2, "an operation: 0, 1 or 2");
  int operation = CXXV_STEP_OPERATION;
#else
  int operation = nondet_int();
#endif
#ifdef CXXV_REPLY_NOTICE
  operation = 0;
  receiver._append_message(incoming_message(qc, qb), -1);
#else
  if (operation == 0) {
    receiver._append_message(incoming_message(qc, qb), nondet_int());
  } else if (operation == 1) {
    Message* message;
    if (nondet_bool()) {
      message = notify_message();
    } else {
      message = incoming_message(qc, qb);
    }
    receiver._append_message(message);
  } else {
    CXXV_ASSUME(!empty);
    receiver.remove_first_message();
  }
#endif

  // The mailbox after: without its head, or with one message appended at
  // the tail (the message, or a refused reply's error reply), or as it was.
  Charges after;
  if (operation != 0 && operation != 1) {
    after = rest;
  } else if (receiver.messages_.tail_ != old_tail) {
    auto* appended = static_cast<Message*>(receiver.messages_.tail_);
    Charges added = charges_of(appended);
    CXXV_ASSERT(charges_ok(added), "queue only system messages of nonnegative size");
    CXXV_ASSERT(sum_fits(before, added), "the charges stay representable");
    after = sum(before, added);
  } else {
    after = before;
  }
  // Read once: each read walks the share list (a smaller formula).
  Charges now = counters(receiver);
  CXXV_ASSERT(shares_ok(receiver) && same(now, after),
              "the counters are the charges of the queued messages");
  CXXV_ASSERT(quota_ok(now, qc, qb, count_quota, bytes_quota),
              "the restricted senders' messages stay within the restricted quotas");
  CXXV_ASSERT(aggregate_ok(now, count_quota, bytes_quota),
              "the restricted senders together stay within RECEIVER_FACTOR - 1 times the receiver's quotas");
  CXXV_ASSERT(total_ok(now, count_quota, bytes_quota),
              "the mailbox stays within the receiver's quotas and the error replies' allowance");
}
