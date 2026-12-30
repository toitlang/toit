// Copyright (C) 2026 Toit contributors.

// The shares of messaging-restricted senders across receivers and sender
// groups (Process::shares_, SenderShare):
// 1. A sender group's quota is per receiver: sender A's message to
//    receiver r2 is admitted against A's share of r2, whatever A has queued
//    at r1 (a receiver that doesn't process its messages holds only A's
//    share of its own mailbox), and a second sender group B is admitted at
//    r1 against its own share, whatever A has queued there (no lockout).
//    A second message of A to r1 is admitted against A's share of r1.
// 2. Every share is freed with its group's last queued message: once the
//    receivers drained their mailboxes they have no shares and their
//    restricted totals are 0.
// 3. With CXXV_SEND_AFTER_FREE (job mailbox-sender-budget-again): after
//    that, A's next message to r1 is admitted against a new share, which
//    is freed with it in turn (a use of the freed share would be flagged).
//    A job of its own: in this one the leak mutant's first reported leak
//    stays the same object.
// --memory-leak-check: nothing allocated is left.

#include "prelude.h"
#ifdef CXXV_ESP32_CONFIG
#include "device_esp32.h"
#endif
#define private public
#define protected public
#include "process.cc"
#include "process_group.cc"
#include "messaging.cc"
#undef protected
#undef private

using namespace toit;

extern VM vm;
extern Scheduler scheduler;
extern ProcessGroup rgroup;
extern Process r1, r2;
VM* VM::current_ = &vm;
extern Mutex mailbox_mutex;
Mutex* OS::process_mutex_ = &mailbox_mutex;

void Locker::enter() {}
void Locker::leave() {}

static bool fits_sender(word used, word added, word limit) {
  if (used < 0 || added < 0 || added > INTPTR_MAX - used) return false;
  return limit <= 0 || used + added <= limit;
}

static SystemMessage* make_restricted(int gid, int pid, word size, word max_count, word max_bytes) {
  auto* msg = new SystemMessage(SYSTEM_RPC_REQUEST, gid, pid, static_cast<uint8*>(nullptr));
  CXXV_ASSUME(msg != nullptr);
  msg->set_size(size);
  msg->set_restricted(max_count, max_bytes);
  return msg;
}

static SenderShare* share_of(Process& p, int gid) {
  SenderShare* share = p.shares_;
  if (share != nullptr && share->gid != gid) share = share->next;
  return share != nullptr && share->gid == gid ? share : nullptr;
}

int main() {
#ifdef CXXV_ESP32_CONFIG
  cxxv_esp32_setup();
  // A floor that admits the messages: the subject here is the shares.
  CXXV_ASSUME(cxxv_sandbox_heap_floor_kb == 0);
#else
  Flags::sandbox_heap_floor = 0;
  Flags::sandbox_system_heap = 0;
  simulated_sandbox_bytes = 0;
#endif
  static_assert(WORD_BIT_SIZE == CXXV_WORD_BITS, "counter width");
  vm.scheduler_ = &scheduler;

  // Trusted receivers without mailbox quotas (the system process, a trusted
  // provider): only the senders' quotas apply.
  PrimitivePolicy receiver_policy;
  receiver_policy.kind_ = PrimitivePolicy::TRUSTED;
  receiver_policy.quotas_.max_mailbox_messages = 0;
  receiver_policy.quotas_.max_mailbox_bytes = 0;

  new (&rgroup) ProcessGroup(10, nullptr, nullptr, &receiver_policy);
  new (&r1) Process(static_cast<ProcessRunner*>(nullptr), &rgroup, nullptr);
  new (&r2) Process(static_cast<ProcessRunner*>(nullptr), &rgroup, nullptr);
  r1.messages_.anchor_.next_ = nullptr;
  r1.messages_.tail_ = &r1.messages_.anchor_;
  r2.messages_.anchor_.next_ = nullptr;
  r2.messages_.tail_ = &r2.messages_.anchor_;
  r1.shares_ = nullptr;
  r2.shares_ = nullptr;

  word qa_count = nondet_word(), qa_bytes = nondet_word();
  word qb_count = nondet_word(), qb_bytes = nondet_word();
  CXXV_ASSUME(qa_count > 0 && qa_bytes > 0 && qb_count > 0 && qb_bytes > 0);

  word s1 = nondet_word(), s2 = nondet_word(), s3 = nondet_word(), s4 = nondet_word(), sb = nondet_word();
  CXXV_ASSUME(0 <= s1 && s1 <= 0x0fffffff && 0 <= s2 && s2 <= 0x0fffffff &&
              0 <= s3 && s3 <= 0x0fffffff && 0 <= s4 && s4 <= 0x0fffffff && 0 <= sb && sb <= 0x0fffffff);

  // Sender A (gid 1) to r1.
  SystemMessage* m1 = make_restricted(1, 11, s1, qa_count, qa_bytes);
  bool ok1 = r1._append_message(m1, -1);
  bool exp1 = fits_sender(0, 1, qa_count) && fits_sender(0, s1, qa_bytes);
  if (!ok1) delete m1;

  // Sender A to a DIFFERENT receiver r2: its share of r2 is empty, whatever
  // it queued at r1.
  SystemMessage* m2 = make_restricted(1, 11, s2, qa_count, qa_bytes);
  bool ok2 = r2._append_message(m2, -1);
  bool exp2 = fits_sender(0, 1, qa_count) && fits_sender(0, s2, qa_bytes);
  if (!ok2) delete m2;

  // Sender B (gid 2) to r1: its own share, whatever A queued there.
  SystemMessage* mb = make_restricted(2, 22, sb, qb_count, qb_bytes);
  bool okb = r1._append_message(mb, -1);
  bool expb = fits_sender(0, 1, qb_count) && fits_sender(0, sb, qb_bytes);
  if (!okb) delete mb;

  // Sender A to r1 again: against what A already has queued there.
  word used_count_a = ok1 ? 1 : 0;
  word used_bytes_a = ok1 ? s1 : 0;
  SystemMessage* m3 = make_restricted(1, 11, s3, qa_count, qa_bytes);
  bool ok3 = r1._append_message(m3, -1);
  bool exp3 = fits_sender(used_count_a, 1, qa_count) && fits_sender(used_bytes_a, s3, qa_bytes);
  if (!ok3) delete m3;

  SenderShare* a1 = share_of(r1, 1);
  SenderShare* a2 = share_of(r2, 1);
  SenderShare* b1 = share_of(r1, 2);
  word a1_count = (ok1 ? 1 : 0) + (ok3 ? 1 : 0);
  word a1_bytes = (ok1 ? s1 : 0) + (ok3 ? s3 : 0);
  CXXV_ASSERT(ok1 == exp1 && ok2 == exp2 && okb == expb && ok3 == exp3 &&
              (a1_count == 0 ? a1 == nullptr : a1 != nullptr && a1->count == a1_count && a1->bytes == a1_bytes) &&
              (ok2 ? a2 != nullptr && a2->count == 1 && a2->bytes == s2 : a2 == nullptr) &&
              (okb ? b1 != nullptr && b1->count == 1 && b1->bytes == sb : b1 == nullptr),
              "admit each sender group against its own share of each receiver");

  // The receivers drain their mailboxes, in FIFO order.
  if (ok1) r1.remove_first_message();
  if (okb) r1.remove_first_message();
  if (ok3) r1.remove_first_message();
  if (ok2) r2.remove_first_message();

  CXXV_ASSERT(!r1.has_messages() && !r2.has_messages() && r1.shares_ == nullptr && r2.shares_ == nullptr &&
              r1.restricted_count_ == 0 && r1.restricted_bytes_ == 0 &&
              r2.restricted_count_ == 0 && r2.restricted_bytes_ == 0,
              "refund and free the shares as queued messages drain");

#ifdef CXXV_SEND_AFTER_FREE
  // Sender A to r1 once more, after its share there was freed: admitted
  // against a new, empty share (a freed share is neither reused nor read).
  SystemMessage* m4 = make_restricted(1, 11, s4, qa_count, qa_bytes);
  bool ok4 = r1._append_message(m4, -1);
  bool exp4 = fits_sender(0, 1, qa_count) && fits_sender(0, s4, qa_bytes);
  if (!ok4) delete m4;
  SenderShare* a4 = share_of(r1, 1);
  CXXV_ASSERT(ok4 == exp4 && (ok4 ? a4 != nullptr && a4->count == 1 && a4->bytes == s4 && a4->next == nullptr
                                 : r1.shares_ == nullptr),
              "admit a sender group again with a new share after its last one was freed");
  if (ok4) r1.remove_first_message();
  CXXV_ASSERT(!r1.has_messages() && r1.shares_ == nullptr && r1.restricted_count_ == 0,
              "free the new share with its message");
#endif
}
