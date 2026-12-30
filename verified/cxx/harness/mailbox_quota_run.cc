// Copyright (C) 2026 Toit contributors.

// The mailbox invariant of mailbox_quota_step (mailbox_quota.h) on the
// first operations of a new process: the base case of the induction, and
// the invariant over every queued message (not a summary). From the
// counters and the empty FIFO the Process constructor makes,
// CXXV_RUN_STEPS operations, each a symbolic choice of
// _append_message(SystemMessage*, reply_to), _append_message(Message*)
// and remove_first_message() with symbolic messages, sizes and quotas.
// The harness keeps the queued messages in order (`queue`: an append adds
// the FIFO's new tail, a removal drops the head, and the FIFO's head is
// checked against it); after each operation the counters are the charges
// of the queued messages and the bounds hold. Replies carry no data here
// (the error replies are mailbox_quota_step's CXXV_REPLY_NOTICE job).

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
VM* VM::current_ = &vm;
extern Mutex mailbox_mutex;
Mutex* OS::process_mutex_ = &mailbox_mutex;

void Locker::enter() {}
void Locker::leave() {}

#include "mailbox_quota.h"

// Two operations since the mailbox shares (2026-12-29): with three, the
// solver ran out of the jobs' 4 GB (the shares of two sender groups and
// their allocation in every step); two still create, extend and free a
// share, and mailbox_quota_step covers every longer sequence.
#ifndef CXXV_RUN_STEPS
#define CXXV_RUN_STEPS 2
#endif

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
  policy.kind_ = nondet_bool() ? PrimitivePolicy::UNTRUSTED : PrimitivePolicy::TRUSTED;
#ifndef CXXV_ESP32_CONFIG
  Flags::sandbox_heap_floor = nondet_int();
  Flags::sandbox_system_heap = nondet_int();
  simulated_sandbox_bytes = 0;
#endif
  int capacity = nondet_int();
  CXXV_ASSUME(0 <= capacity && capacity <= 2);
  policy.quotas_.max_send_grants = capacity;
  int grants_storage[2] = {0, 0};
  group->grants_ = grants_storage;
  group->grants_count_ = 0;
  word qc = nondet_word(), qb = nondet_word();
  CXXV_ASSUME(qc > 0 && qb > 0);

  // The empty FIFO of LinkedFifo's constructor (src/linked.h: the tail is the
  // anchor), which ESBMC does not run inside Process's (as in mailbox_delivery).
  receiver.messages_.anchor_.next_ = nullptr;
  receiver.messages_.tail_ = &receiver.messages_.anchor_;
  // The queued messages, in order: queue[first..count).
  Message* queue[CXXV_RUN_STEPS];
  int first = 0, count = 0;
  CXXV_ASSERT(!receiver.has_messages() && receiver.shares_ == nullptr && same(counters(receiver), no_charges()),
              "a new process has an empty mailbox and zero counters");
  for (int i = 0; i < CXXV_RUN_STEPS; i++) {
    MessageFIFO::Element* old_tail = receiver.messages_.tail_;
    int operation = nondet_int();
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
      CXXV_ASSUME(first < count);
      CXXV_ASSERT(receiver.peek_message() == queue[first], "the FIFO's head is the oldest queued message");
      receiver.remove_first_message();
      first++;
    }
    if (operation == 0 || operation == 1) {
      if (receiver.messages_.tail_ != old_tail) queue[count++] = static_cast<Message*>(receiver.messages_.tail_);
    }
    CXXV_ASSERT(receiver.has_messages() == (first < count), "the FIFO holds the queued messages");
    // After every operation, not only before a removal (two operations
    // show a notification queued at the head).
    if (first < count) {
      CXXV_ASSERT(receiver.peek_message() == queue[first], "the FIFO's head is the oldest queued message");
    }
    Charges queued = no_charges();
    bool sizes_ok = true;
    for (int j = first; j < count; j++) {
      Charges c = charges_of(queue[j]);
      if (!charges_ok(c) || !sum_fits(queued, c)) sizes_ok = false;
      queued = sum(queued, c);
    }
    CXXV_ASSERT(sizes_ok, "queue only system messages of nonnegative size");
    // Read once: each read walks the share list (a smaller formula).
    Charges now = counters(receiver);
    CXXV_ASSERT(shares_ok(receiver) && same(now, queued),
                "the counters are the charges of the queued messages");
    CXXV_ASSERT(quota_ok(now, qc, qb, count_quota, bytes_quota),
                "the restricted senders' messages stay within the restricted quotas");
    CXXV_ASSERT(aggregate_ok(now, count_quota, bytes_quota),
                "the restricted senders together stay within RECEIVER_FACTOR - 1 times the receiver's quotas");
    CXXV_ASSERT(total_ok(now, count_quota, bytes_quota),
                "the mailbox stays within the receiver's quotas and the error replies' allowance");
  }
}
