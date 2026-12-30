// Copyright (C) 2026 Toit contributors.

#include "prelude.h"
#ifdef CXXV_ESP32_CONFIG
#include "device_esp32.h"
#endif
// ESBMC's nothrow `new` never returns null. The allocation of a new share
// (the only `_new` this job reaches: the error reply's needs reply data,
// which these messages lack) fails nondeterministically instead, and the
// expected outcome is computed from that choice.
static bool share_oom;
static unsigned share_requests;
static bool refuse_share() {
  ++share_requests;
  return share_oom;
}
#define private public
#define protected public
#undef _new
#define _new refuse_share() ? nullptr : new (std::nothrow)
#include "process.cc"
#undef _new
#define _new new (std::nothrow)
#include "process_group.cc"
#undef protected
#undef private

using namespace toit;

extern VM vm;
extern Scheduler scheduler;
VM* VM::current_ = &vm;
extern Mutex mailbox_mutex;
Mutex* OS::process_mutex_ = &mailbox_mutex;
static unsigned acquisitions;
static bool held;
static SystemMessage* released;
static Process* locked_receiver;
static MessageFIFO::Element* tail_at_unlock;
static word count_at_unlock, bytes_at_unlock, grants_at_unlock, restricted_count_at_unlock, restricted_bytes_at_unlock;
static SenderShare* shares_at_unlock;
static word share_count_at_unlock, share_bytes_at_unlock;

// The sender's share (gid 1) of a mailbox whose list holds at most a share
// of gid 2 and one of gid 1.
static SenderShare* sender_share(Process* p) {
  SenderShare* share = p->shares_;
  if (share != nullptr && share->gid != 1) share = share->next;
  return share;
}
// The receiver's queue, counters and grants as the acquisition found them:
// the delivery changes nothing before it holds the lock (other senders and
// the receiver's removal change them under the lock concurrently).
static MessageFIFO::Element* tail_at_lock;
static word count_at_lock, bytes_at_lock, grants_at_lock, restricted_count_at_lock, restricted_bytes_at_lock;
static SenderShare* shares_at_lock;
static word share_count_at_lock, share_bytes_at_lock;
static int* grant_storage_at_lock;
static word simulated_at_lock;

void Locker::enter() {
  CXXV_ASSERT(!held && mutex() == &mailbox_mutex, "enter the process mailbox mutex");
  tail_at_lock = locked_receiver->messages_.tail_;
  count_at_lock = locked_receiver->mailbox_count_;
  bytes_at_lock = locked_receiver->mailbox_bytes_;
  restricted_count_at_lock = locked_receiver->restricted_count_;
  restricted_bytes_at_lock = locked_receiver->restricted_bytes_;
  shares_at_lock = locked_receiver->shares_;
  if (SenderShare* share = sender_share(locked_receiver)) {
    share_count_at_lock = share->count;
    share_bytes_at_lock = share->bytes;
  }
  grants_at_lock = locked_receiver->group()->grants_count_;
  grant_storage_at_lock = locked_receiver->group()->grants_;
#ifndef CXXV_ESP32_CONFIG
  simulated_at_lock = simulated_sandbox_bytes.load();
#endif
  held = true;
  ++acquisitions;
}

void Locker::leave() {
  CXXV_ASSERT(held && mutex() == &mailbox_mutex, "release the process mailbox mutex");
  tail_at_unlock = locked_receiver->messages_.tail_;
  count_at_unlock = locked_receiver->mailbox_count_;
  bytes_at_unlock = locked_receiver->mailbox_bytes_;
  restricted_count_at_unlock = locked_receiver->restricted_count_;
  restricted_bytes_at_unlock = locked_receiver->restricted_bytes_;
  grants_at_unlock = locked_receiver->group()->grants_count_;
  shares_at_unlock = locked_receiver->shares_;
  if (SenderShare* share = sender_share(locked_receiver)) {
    share_count_at_unlock = share->count;
    share_bytes_at_unlock = share->bytes;
  }
  held = false;
}

void SystemMessage::free_data_and_externals() {
  CXXV_ASSERT(released == nullptr, "destroy a system message only once");
  released = this;
}

// The quota of a restricted sender's share: the sender's quota, and at
// most the receiver's when it has one (positive).
static word share_limit(word sender, word receiver) {
  if (receiver <= 0) return sender;
  if (sender <= 0) return receiver;
  return sender < receiver ? sender : receiver;
}

static bool fits(word used, word added, word limit, uword multiplier) {
  if (used < 0 || added < 0) return false;
  uword sum = static_cast<uword>(used) + static_cast<uword>(added);
  return sum <= static_cast<uword>(INTPTR_MAX) &&
         (limit <= 0 || sum / multiplier + (sum % multiplier != 0) <= static_cast<uword>(limit));
}

int main() {
  static_assert(WORD_BIT_SIZE == CXXV_WORD_BITS, "counter width");
  PrimitivePolicy policy;
  vm.scheduler_ = &scheduler;
  auto* group = new ProcessGroup(1, nullptr, nullptr, &policy);
  CXXV_ASSUME(group != nullptr);
  auto* process = new Process(static_cast<ProcessRunner*>(nullptr), group, nullptr);
  CXXV_ASSUME(process != nullptr);
  Process& receiver = *process;
  locked_receiver = process;
  receiver.messages_.anchor_.next_ = nullptr;
  receiver.messages_.tail_ = &receiver.messages_.anchor_;
  ObjectNotifyMessage prefix(nullptr);
  bool prefixed = nondet_bool();
  if (prefixed) receiver.messages_.append(&prefix);
  SystemMessage incoming(SYSTEM_RPC_REQUEST, 1, 2);
  auto* message = &incoming;
  word size = nondet_word();
  message->set_size(size);
  bool restricted = nondet_bool();
  word sender_count = nondet_word(), sender_bytes = nondet_word();
  if (restricted) message->set_restricted(sender_count, sender_bytes);
  word count = nondet_word(), bytes = nondet_word();
  receiver.mailbox_count_ = count;
  receiver.mailbox_bytes_ = bytes;
  // All restricted senders' messages: any counters.
  word restricted_count = nondet_word(), restricted_bytes = nondet_word();
  receiver.restricted_count_ = restricted_count;
  receiver.restricted_bytes_ = restricted_bytes;
  share_oom = nondet_bool();
  // The shares of the mailbox: maybe one of another sender group (gid 2),
  // then maybe the sender's (gid 1), with any counters.
  SenderShare other_share = {nullptr, 2, nondet_word(), nondet_word()};
  bool has_other = nondet_bool();
  bool has_share = nondet_bool();
  word share_count = nondet_word(), share_bytes = nondet_word();
  CXXV_ASSUME(!has_share || share_count > 0);
  SenderShare* own_share = nullptr;
  if (has_share) {
    own_share = new SenderShare();
    CXXV_ASSUME(own_share != nullptr);
    own_share->next = nullptr;
    own_share->gid = 1;
    own_share->count = share_count;
    own_share->bytes = share_bytes;
  }
  if (has_other) {
    other_share.next = own_share;
    receiver.shares_ = &other_share;
  } else {
    receiver.shares_ = own_share;
  }
  SenderShare* shares_before = receiver.shares_;
  word used_count = has_share ? share_count : 0;
  word used_bytes = has_share ? share_bytes : 0;
  word count_limit = nondet_word(), byte_limit = nondet_word();
  policy.quotas_.max_mailbox_messages = count_limit;
  policy.quotas_.max_mailbox_bytes = byte_limit;
  // The sandbox heap floor (host: on the simulated system heap). A message
  // to a sandbox or from a messaging-restricted sender is charged to it.
  bool sandboxed_receiver = nondet_bool();
  policy.kind_ = sandboxed_receiver ? PrimitivePolicy::UNTRUSTED : PrimitivePolicy::TRUSTED;
  bool charged = sandboxed_receiver || restricted;
#ifdef CXXV_ESP32_CONFIG
  // The ESP32 configuration (device_esp32.h): the floor is the Kconfig value
  // (H-KCFG); the message is allocated already, so the floor test is that
  // the free system heap the VM reads for it (H-CAPS: any value) is at
  // least the floor (Process::message_floor_allows_locked, TOIT_FREERTOS);
  // there is no simulated system heap to charge. floor_room is computed
  // after the delivery, from that read.
  cxxv_esp32_setup();
  word floor = static_cast<word>(cxxv_sandbox_heap_floor_kb) * KB;
  unsigned reads_before = cxxv_free_reads;
#else
  int floor = nondet_int(), system_heap = nondet_int();
  word simulated = nondet_word();
  CXXV_ASSUME(simulated >= 0 && (size < 0 || simulated <= INTPTR_MAX - size));
  Flags::sandbox_heap_floor = floor;
  Flags::sandbox_system_heap = system_heap;
  simulated_sandbox_bytes = simulated;
  word free = simulated >= system_heap ? 0 : system_heap - simulated;
  bool floor_room = !charged || floor <= 0 || (!restricted && count == 0) ||
                    (free >= floor && free - floor >= size);
#endif

  int capacity = nondet_int(), grants = nondet_int();
  CXXV_ASSUME(0 <= grants && grants <= capacity && capacity <= 2);
  policy.quotas_.max_send_grants = capacity;
  int grants_storage[2] = {13, 17};
  bool has_storage = grants != 0 || nondet_bool();
  group->grants_ = has_storage ? grants_storage : nullptr;
  group->grants_count_ = grants;
  int reply_to = nondet_int();
  bool had_grant = (grants >= 1 && reply_to == 13) || (grants == 2 && reply_to == 17);
  bool room = fits(count, 1, count_limit, PolicyQuotas::RECEIVER_FACTOR) &&
                  fits(bytes, size, byte_limit, PolicyQuotas::RECEIVER_FACTOR) &&
                  (!restricted || (fits(used_count, 1, share_limit(sender_count, count_limit), 1) &&
                                   fits(used_bytes, size, share_limit(sender_bytes, byte_limit), 1) &&
                                   fits(restricted_count, 1, count_limit, PolicyQuotas::RECEIVER_FACTOR - 1) &&
                                   fits(restricted_bytes, size, byte_limit, PolicyQuotas::RECEIVER_FACTOR - 1)));
  MessageFIFO::Element* tail_before = receiver.messages_.tail_;
  bool admitted = receiver._append_message(message, reply_to);
#ifdef CXXV_ESP32_CONFIG
  bool floor_room = !charged || floor <= 0 || (!restricted && count == 0) ||
                    (cxxv_free_reads > reads_before && cxxv_last_free_read >= floor);
#endif
  bool needs_grant = reply_to >= 0 && !had_grant;
  // The sender's first message here needs a new share: without the
  // memory for it (share_oom) the message is refused.
  SenderShare* share_after = sender_share(&receiver);
  bool new_share = restricted && !has_share;
  bool expected = room && floor_room && (!needs_grant || (grants < capacity && group->grants_ != nullptr)) &&
                  (!new_share || !share_oom);
  CXXV_ASSERT(admitted == expected && !held && acquisitions == 1 && released == nullptr,
              "admit exactly when mailbox and requested reply grant permit, retaining ownership on rejection");
  CXXV_ASSERT(share_requests == (new_share && room && floor_room ? 1u : 0u),
              "allocate a share only for a sender group's first message that the quotas and the floor admit");
  CXXV_ASSERT(tail_at_lock == tail_before && count_at_lock == count && bytes_at_lock == bytes &&
              shares_at_lock == shares_before &&
              (!has_share || (share_count_at_lock == share_count && share_bytes_at_lock == share_bytes)) &&
              restricted_count_at_lock == restricted_count && restricted_bytes_at_lock == restricted_bytes &&
              grants_at_lock == grants && grant_storage_at_lock == (has_storage ? grants_storage : nullptr)
#ifndef CXXV_ESP32_CONFIG
              && simulated_at_lock == simulated
#endif
              , "admit and charge only under the mailbox lock");
  CXXV_ASSERT(group->grants_count_ == grants + (admitted && needs_grant) &&
              (reply_to < 0 || group->may_send_to(reply_to) == (had_grant || admitted)),
              "publish a new reply grant only with a delivered request");
  CXXV_ASSERT((grants == 0 || group->grants_[0] == 13) && (grants < 2 || group->grants_[1] == 17),
              "preserve every existing grant");
  CXXV_ASSERT((room && floor_room) || group->grants_ == (has_storage ? grants_storage : nullptr),
              "mailbox or floor rejection does not allocate grant storage");
#ifndef CXXV_ESP32_CONFIG
  CXXV_ASSERT(simulated_sandbox_bytes == simulated + (admitted && charged && system_heap > 0 ? size : 0),
              "charge an admitted message to the simulated system heap exactly when it is floor-charged");
#endif
  CXXV_ASSERT(receiver.mailbox_count_ == (admitted ? count + 1 : count) &&
              receiver.mailbox_bytes_ == (admitted ? bytes + size : bytes) &&
              receiver.restricted_count_ == restricted_count + (admitted && restricted) &&
              receiver.restricted_bytes_ == restricted_bytes + (admitted && restricted ? size : 0) &&
              (admitted && restricted
                   ? share_after != nullptr && share_after->gid == 1 && share_after->next == nullptr &&
                     share_after->count == used_count + 1 && share_after->bytes == used_bytes + size
                   : share_after == own_share && (!has_share || (own_share->count == share_count &&
                                                                 own_share->bytes == share_bytes))) &&
              (has_other ? receiver.shares_ == &other_share && other_share.gid == 2 : receiver.shares_ == share_after),
              "charge both counters exactly once for each applicable quota on admission");
  MessageFIFO::Element* incoming_link = message;
  MessageFIFO::Element* old_tail = prefixed ? static_cast<MessageFIFO::Element*>(&prefix) : &receiver.messages_.anchor_;
  CXXV_ASSERT(receiver.messages_.tail_ == (admitted ? incoming_link : old_tail) &&
              receiver.messages_.anchor_.next_ == (prefixed ? old_tail : admitted ? incoming_link : nullptr),
              "append only the accepted message at the tail, preserving the old head");
  CXXV_ASSERT(message->next_ == nullptr && prefix.next_ == (prefixed && admitted ? incoming_link : nullptr),
              "link only the prior tail to the accepted message");
  CXXV_ASSERT(tail_at_unlock == receiver.messages_.tail_ && count_at_unlock == receiver.mailbox_count_ &&
              bytes_at_unlock == receiver.mailbox_bytes_ && grants_at_unlock == group->grants_count_ &&
              shares_at_unlock == receiver.shares_ &&
              restricted_count_at_unlock == receiver.restricted_count_ &&
              restricted_bytes_at_unlock == receiver.restricted_bytes_ &&
              (share_after == nullptr || (share_count_at_unlock == share_after->count &&
                                          share_bytes_at_unlock == share_after->bytes)),
              "complete grant publication, mailbox charging and FIFO insertion before unlocking");
}
