// Copyright (C) 2026 Toit contributors.

#include "prelude.h"
#ifdef CXXV_ESP32_CONFIG
#include "device_esp32.h"
#endif
#define private public
#define protected public
#include "process.cc"
#undef protected
#undef private

using namespace toit;

extern Process receiver;
extern Mutex mailbox_mutex;
extern ObjectNotifier notifier;
extern MessageFIFO::Element* arbitrary_link();
Mutex* OS::process_mutex_ = &mailbox_mutex;
static bool held;
static unsigned acquisitions;
static unsigned destructions;
static Message* head_at_unlock;
static MessageFIFO::Element* tail_at_unlock;
static word count_at_unlock, bytes_at_unlock, restricted_count_at_unlock, restricted_bytes_at_unlock;
static SenderShare* shares_at_unlock;
// The queue and the counters as the last acquisition found them: the
// removal changes nothing before it holds the lock (a sender appends under
// the lock concurrently; an unlink before it races with the append).
static Message* head_at_lock;
static MessageFIFO::Element* tail_at_lock;
static word count_at_lock, bytes_at_lock, restricted_count_at_lock, restricted_bytes_at_lock;
static SenderShare* shares_at_lock;
// The head's share (gid 1), when the head is restricted, and its counters
// as the last acquisition found them.
static SenderShare* head_share;
static word share_count_at_lock, share_bytes_at_lock, share_count_at_unlock, share_bytes_at_unlock;

// The share of gid 1 while it is in the list (a freed share is not read).
static SenderShare* listed_head_share() {
  SenderShare* share = receiver.shares_;
  if (share != nullptr && share->gid != 1) share = share->next;
  return share;
}

void Locker::enter() {
  CXXV_ASSERT(!held && mutex() == &mailbox_mutex, "acquire the process mailbox mutex");
  head_at_lock = receiver.messages_.first();
  tail_at_lock = receiver.messages_.tail_;
  count_at_lock = receiver.mailbox_count_;
  bytes_at_lock = receiver.mailbox_bytes_;
  restricted_count_at_lock = receiver.restricted_count_;
  restricted_bytes_at_lock = receiver.restricted_bytes_;
  shares_at_lock = receiver.shares_;
  if (SenderShare* share = listed_head_share()) {
    share_count_at_lock = share->count;
    share_bytes_at_lock = share->bytes;
  }
  held = true;
  ++acquisitions;
}

void Locker::leave() {
  CXXV_ASSERT(held && mutex() == &mailbox_mutex, "release the process mailbox mutex");
  head_at_unlock = receiver.messages_.first();
  tail_at_unlock = receiver.messages_.tail_;
  count_at_unlock = receiver.mailbox_count_;
  bytes_at_unlock = receiver.mailbox_bytes_;
  restricted_count_at_unlock = receiver.restricted_count_;
  restricted_bytes_at_unlock = receiver.restricted_bytes_;
  shares_at_unlock = receiver.shares_;
  if (SenderShare* share = listed_head_share()) {
    share_count_at_unlock = share->count;
    share_bytes_at_unlock = share->bytes;
  }
  held = false;
}

static void observe_destruction(Message* head) {
  CXXV_ASSERT(held && head->next_ == nullptr && receiver.messages_.first() != head,
              "unlink the head before destroying it under the mailbox lock");
  ++destructions;
}

void SystemMessage::free_data_and_externals() { observe_destruction(this); }

class ObservedNotify : public ObjectNotifyMessage {
 public:
  explicit ObservedNotify(ObjectNotifier* owner) : ObjectNotifyMessage(owner) {}
  ~ObservedNotify() override { observe_destruction(this); }
};

int main() {
#ifdef CXXV_ESP32_CONFIG
  // The ESP32 configuration (ILP32-esp32, device_esp32.h): the floor
  // settings are the Kconfig values (H-KCFG), the free system heap is
  // heap_caps_get_free_size's (H-CAPS); no simulated system heap.
  cxxv_esp32_setup();
#endif
  static_assert(WORD_BIT_SIZE == CXXV_WORD_BITS, "counter width");
  receiver.messages_.anchor_.next_ = nullptr;
  receiver.messages_.tail_ = &receiver.messages_.anchor_;
  receiver.shares_ = nullptr;
  CXXV_ASSERT(!receiver.has_messages() && receiver.peek_message() == nullptr,
              "empty mailbox has no observable head");
  bool system = nondet_bool();
  bool restricted = system && nondet_bool();
  bool retained = !system && nondet_bool();
  word size = nondet_word();
  CXXV_ASSUME(size >= 0);
  Message* head;
  if (system) {
    auto* incoming = new SystemMessage(SYSTEM_RPC_REQUEST, 1, 2);
    CXXV_ASSUME(incoming != nullptr);
    incoming->set_size(size);
    if (restricted) incoming->set_restricted(1, size);
    head = incoming;
  } else {
    auto* incoming = new ObservedNotify(retained ? &notifier : nullptr);
    CXXV_ASSUME(incoming != nullptr);
    incoming->mark_queued();
    head = incoming;
  }
  receiver.messages_.append(head);
  ObjectNotifyMessage successor(nullptr);
  bool has_successor = nondet_bool();
  // Only the head is removed. Represent an arbitrary suffix by its first
  // outgoing link and cached tail. Removal needs no interior nodes.
  MessageFIFO::Element* suffix = nullptr;
  if (has_successor) {
    receiver.messages_.append(&successor);
    suffix = arbitrary_link();
    successor.next_ = suffix;
    if (suffix != nullptr) receiver.messages_.tail_ = arbitrary_link();
  }
  MessageFIFO::Element* original_tail = receiver.messages_.tail_;

  word count = nondet_word(), bytes = nondet_word();
  CXXV_ASSUME(count >= system && bytes >= (system ? size : 0));
  receiver.mailbox_count_ = count;
  receiver.mailbox_bytes_ = bytes;
  // The restricted total holds at least the head when it is restricted.
  word restricted_count = nondet_word(), restricted_bytes = nondet_word();
  CXXV_ASSUME(!restricted || (restricted_count >= 1 && restricted_bytes >= size));
  receiver.restricted_count_ = restricted_count;
  receiver.restricted_bytes_ = restricted_bytes;
  // The shares: maybe one of another sender group (gid 2), then, for a
  // restricted head, the share of its group (gid 1), which holds at least
  // the head.
  SenderShare other_share = {nullptr, 2, 1, 0};
  bool has_other = nondet_bool();
  word share_count = nondet_word(), share_bytes = nondet_word();
  if (restricted) {
    CXXV_ASSUME(share_count >= 1 && share_bytes >= size);
    head_share = new SenderShare();
    CXXV_ASSUME(head_share != nullptr);
    head_share->next = nullptr;
    head_share->gid = 1;
    head_share->count = share_count;
    head_share->bytes = share_bytes;
  }
  if (has_other) {
    other_share.next = head_share;
    receiver.shares_ = &other_share;
  } else {
    receiver.shares_ = head_share;
  }
  SenderShare* shares_before = receiver.shares_;
  // The head's share goes with the group's last message here.
  bool share_freed = restricted && share_count == 1;
  SenderShare* shares_after = share_freed ? (has_other ? &other_share : nullptr) : shares_before;
  CXXV_ASSERT(receiver.has_messages() && receiver.peek_message() == head,
              "observe the same queued head before removal");
  receiver.remove_first_message();
  CXXV_ASSERT(!held && acquisitions == 5, "each observation and removal holds one lock");
  // The removal's acquisition is the last one: it found the queue and the
  // counters as they were before the call.
  CXXV_ASSERT(head_at_lock == head && tail_at_lock == original_tail && count_at_lock == count &&
              bytes_at_lock == bytes && shares_at_lock == shares_before &&
              restricted_count_at_lock == restricted_count && restricted_bytes_at_lock == restricted_bytes &&
              (!restricted || (share_count_at_lock == share_count && share_bytes_at_lock == share_bytes)),
              "take the mailbox lock before changing the queue or the counters");
  CXXV_ASSERT(destructions == (retained ? 0 : 1), "destroy exactly the released head");
  if (retained) {
    auto* notification = static_cast<ObjectNotifyMessage*>(head);
    CXXV_ASSERT(!notification->is_queued() && notification->object_notifier() == &notifier &&
                notification->next_ == nullptr, "return a detached notification to its owner");
  }
  CXXV_ASSERT(receiver.mailbox_count_ == count - system &&
              receiver.mailbox_bytes_ == bytes - (system ? size : 0) &&
              receiver.restricted_count_ == restricted_count - restricted &&
              receiver.restricted_bytes_ == restricted_bytes - (restricted ? size : 0) &&
              receiver.shares_ == shares_after && (!has_other || other_share.next == (share_freed ? nullptr : head_share)) &&
              (!restricted || share_freed ||
               (head_share->count == share_count - 1 && head_share->bytes == share_bytes - size)),
              "refund the head's exact charges once");
  MessageFIFO::Element* expected_tail = has_successor
      ? original_tail : &receiver.messages_.anchor_;
  CXXV_ASSERT(head_at_unlock == (has_successor ? &successor : nullptr) &&
              tail_at_unlock == expected_tail && count_at_unlock == receiver.mailbox_count_ &&
              bytes_at_unlock == receiver.mailbox_bytes_ && shares_at_unlock == receiver.shares_ &&
              restricted_count_at_unlock == receiver.restricted_count_ &&
              restricted_bytes_at_unlock == receiver.restricted_bytes_ &&
              (!restricted || share_freed ||
               (share_count_at_unlock == head_share->count && share_bytes_at_unlock == head_share->bytes)),
              "publish the new queue and counters before unlock");
  CXXV_ASSERT(receiver.messages_.tail_ == expected_tail && successor.next_ == suffix &&
              receiver.peek_message() == (has_successor ? &successor : nullptr) &&
              receiver.has_messages() == has_successor, "preserve the successor or restore the empty FIFO");
}
