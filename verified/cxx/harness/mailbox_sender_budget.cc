// Copyright (C) 2026 Toit contributors.

// Sender-attributed outbound mailbox budgets (`MailboxBudget`):
// 1. Outbound count and byte quotas of a messaging-restricted sender group are
//    enforced cumulatively across distinct receivers, while a second restricted
//    sender group's own budget is admitted independently at the same receiver.
// 2. Releasing the sender group's reference while messages remain queued keeps
//    the MailboxBudget live until the last queued message is removed, then
//    frees it cleanly (--memory-leak-check).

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

static SystemMessage* make_restricted(int gid, int pid, word size, word max_count, word max_bytes,
                                      MailboxBudget* budget) {
  auto* msg = new SystemMessage(SYSTEM_RPC_REQUEST, gid, pid, static_cast<uint8*>(nullptr));
  CXXV_ASSUME(msg != nullptr);
  msg->set_size(size);
  msg->set_restricted(max_count, max_bytes);
  msg->set_sender_budget(budget);
  return msg;
}

int main() {
#ifdef CXXV_ESP32_CONFIG
  cxxv_esp32_setup();
  // Ensure the device floor permits the bounded test messages so we isolate
  // sender-budget accounting across receivers.
  CXXV_ASSUME(cxxv_sandbox_heap_floor_kb == 0);
#else
  Flags::sandbox_heap_floor = 0;
  Flags::sandbox_system_heap = 0;
  simulated_sandbox_bytes = 0;
#endif
  static_assert(WORD_BIT_SIZE == CXXV_WORD_BITS, "counter width");
  vm.scheduler_ = &scheduler;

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

  auto* budget_a = new MailboxBudget();
  auto* budget_b = new MailboxBudget();
  CXXV_ASSUME(budget_a != nullptr && budget_b != nullptr);

  word qa_count = nondet_word(), qa_bytes = nondet_word();
  word qb_count = nondet_word(), qb_bytes = nondet_word();
  CXXV_ASSUME(qa_count > 0 && qa_bytes > 0 && qb_count > 0 && qb_bytes > 0);

  word s1 = nondet_word(), s2 = nondet_word(), sb = nondet_word();
  CXXV_ASSUME(0 <= s1 && s1 <= 0x0fffffff && 0 <= s2 && s2 <= 0x0fffffff && 0 <= sb && sb <= 0x0fffffff);

  SystemMessage* m1 = make_restricted(1, 11, s1, qa_count, qa_bytes, budget_a);
  bool ok1 = r1._append_message(m1, -1);
  bool exp1 = fits_sender(0, 1, qa_count) && fits_sender(0, s1, qa_bytes);
  if (!ok1) delete m1;

  word used_count_a = ok1 ? 1 : 0;
  word used_bytes_a = ok1 ? s1 : 0;

  // Second message from sender A goes to a DIFFERENT receiver r2: still
  // checked against sender A's cumulative outbound budget!
  SystemMessage* m2 = make_restricted(1, 11, s2, qa_count, qa_bytes, budget_a);
  bool ok2 = r2._append_message(m2, -1);
  bool exp2 = fits_sender(used_count_a, 1, qa_count) && fits_sender(used_bytes_a, s2, qa_bytes);
  if (!ok2) delete m2;

  // Sender B sends to r1: checked against B's own budget, never starved by A!
  SystemMessage* mb = make_restricted(2, 22, sb, qb_count, qb_bytes, budget_b);
  bool okb = r1._append_message(mb, -1);
  bool expb = fits_sender(0, 1, qb_count) && fits_sender(0, sb, qb_bytes);
  if (!okb) delete mb;

  word final_count_a = used_count_a + (ok2 ? 1 : 0);
  word final_bytes_a = used_bytes_a + (ok2 ? s2 : 0);
  CXXV_ASSERT(ok1 == exp1 && ok2 == exp2 && okb == expb &&
              budget_a->count() == final_count_a && budget_a->bytes() == final_bytes_a &&
              budget_b->count() == (okb ? 1 : 0) && budget_b->bytes() == (okb ? sb : 0),
              "enforce sender outbound budget across all receivers without cross-sender starvation");

  // Exercise both lifetime orders symbolically:
  // - sender_exits_first == true: sender groups release their references while
  //   messages remain queued in r1/r2 (no use-after-free, freed on last drain).
  // - sender_exits_first == false: receivers drain first (sender budgets return
  //   to zero), then sender groups release their references.
  bool sender_exits_first = nondet_bool();
  if (sender_exits_first) {
    budget_a->release();
    budget_b->release();
  }

  if (ok1) r1.remove_first_message();
  if (okb) r1.remove_first_message();
  if (ok2) r2.remove_first_message();

  CXXV_ASSERT(!r1.has_messages() && !r2.has_messages() &&
              r1.restricted_count_ == 0 && r1.restricted_bytes_ == 0 &&
              r2.restricted_count_ == 0 && r2.restricted_bytes_ == 0 &&
              (sender_exits_first || (budget_a->count() == 0 && budget_a->bytes() == 0 &&
                                      budget_b->count() == 0 && budget_b->bytes() == 0)),
              "refund and release sender budgets as queued messages drain");

  if (!sender_exits_first) {
    budget_a->release();
    budget_b->release();
  }
}
