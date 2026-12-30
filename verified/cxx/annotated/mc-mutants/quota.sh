# Copyright (C) 2026 Toit contributors.
#
# The mutants of the quota families (sourced by run.sh at the end of its
# first phase; see mutation-coverage notes): the heap quota and the system
# heap floor (heap_quota_step, heap_quota_run, the heap_quota.h contracts),
# the start mark (sandbox_start), a process's external buffers
# (process_blob_allocation), the mailbox quotas and the mailbox's lock
# discipline (mailbox_room, mailbox_removal, mailbox_delivery,
# mailbox_quota_step, mailbox_quota_run), and the device's free-heap read
# (device_esp32.h). Each mutant is a small defect of src/ that its job must
# reject with exactly the named assertion; it runs in the configurations of
# its family (the family's own options): the hosts' LP64 and ILP32 and one
# device variant, or only where the defect exists. The heap-quota families
# extract part of their code from src/ (heap_quota_inc): their mutants go
# through run.sh's heap_quota_mutant (MUTANT_PREPARE).

# The configurations of the mailbox families: qm_FAMILY NAME FILE PROPERTY
# FROM TO spawns the mutant at LP64, ILP32 and the ESP32 configuration, each
# with that family's options (run.sh, model-check-jobs.sh: device_esp32
# appends ESP32_CONFIG after the family's options).
qm_room() {
  spawn cpp_violation "$1" LP64 64 mailbox_room "$2" "$3" "$4" "$5"
  spawn cpp_violation "$1" ILP32 32 mailbox_room "$2" "$3" "$4" "$5"
}
qm_removal() {
  spawn cpp_violation "$1" LP64 64 mailbox_removal "$2" "$3" "$4" "$5"
  spawn cpp_violation "$1" ILP32 32 mailbox_removal "$2" "$3" "$4" "$5"
  spawn cpp_violation "$1" ILP32-esp32 32 mailbox_removal "$2" "$3" "$4" "$5" "${ESP32_CONFIG[@]}"
}
qm_delivery() {
  spawn cpp_violation "$1" LP64 64 mailbox_delivery "$2" "$3" "$4" "$5" --unwind 4 "${@:6}"
  spawn cpp_violation "$1" ILP32 32 mailbox_delivery "$2" "$3" "$4" "$5" --unwind 4 "${@:6}"
  spawn cpp_violation "$1" ILP32-esp32 32 mailbox_delivery "$2" "$3" "$4" "$5" "${ESP32_CONFIG[@]}" --unwind 4 "${@:6}"
}
# qm_step OPERATION NAME FILE PROPERTY FROM TO [OPTION...]: a mutant of the
# inductive step with the operation that reaches the mutation
# (CXXV_STEP_OPERATION: 0 -append, 1 -notify, 2 -remove; run.sh), in that
# family.
qm_step() {
  local op="-DCXXV_STEP_OPERATION=$1"
  shift
  spawn cpp_violation "$1" LP64 64 mailbox_quota_step "$2" "$3" "$4" "$5" "$op" --unwind 4 "${@:6}"
  spawn cpp_violation "$1" ILP32 32 mailbox_quota_step "$2" "$3" "$4" "$5" "$op" --unwind 4 "${@:6}"
  spawn cpp_violation "$1" ILP32-esp32 32 mailbox_quota_step "$2" "$3" "$4" "$5" "$op" --unwind 4 "${ESP32_CONFIG[@]}" "${@:6}"
}
qm_notice() {
  spawn cpp_violation "$1" LP64 64 mailbox_quota_step "$2" "$3" "$4" "$5" -DCXXV_REPLY_NOTICE --unwind 4
  spawn cpp_violation "$1" ILP32 32 mailbox_quota_step "$2" "$3" "$4" "$5" -DCXXV_REPLY_NOTICE --unwind 4
}
qm_run() {
  spawn cpp_violation "$1" LP64 64 mailbox_quota_run "$2" "$3" "$4" "$5" --unwind 5
  spawn cpp_violation "$1" ILP32 32 mailbox_quota_run "$2" "$3" "$4" "$5" --unwind 5
  spawn cpp_violation "$1" ILP32-esp32 32 mailbox_quota_run "$2" "$3" "$4" "$5" --unwind 5 "${ESP32_CONFIG[@]}"
}
qm_sender_budget() {
  spawn cpp_violation "$1" LP64 64 mailbox_sender_budget "$2" "$3" "$4" "$5" --unwind 4 --memory-leak-check
  spawn cpp_violation "$1" ILP32 32 mailbox_sender_budget "$2" "$3" "$4" "$5" --unwind 4 --memory-leak-check
  spawn cpp_violation "$1" ILP32-abi 32 mailbox_sender_budget "$2" "$3" "$4" "$5" --unwind 4 --memory-leak-check "${DEVICE_ABI_FLAGS[@]}"
  spawn cpp_violation "$1" ILP32-esp32 32 mailbox_sender_budget "$2" "$3" "$4" "$5" --unwind 4 --memory-leak-check "${ESP32_CONFIG[@]}"
}
qm_blob() {
  spawn cpp_violation "$1" LP64 64 process_blob_allocation "$2" "$3" "$4" "$5" --memory-leak-check
  spawn cpp_violation "$1" ILP32 32 process_blob_allocation "$2" "$3" "$4" "$5" --memory-leak-check
  spawn cpp_violation "$1" ILP32-esp32 32 process_blob_allocation "$2" "$3" "$4" "$5" --memory-leak-check "${ESP32_CONFIG[@]}"
}
qm_start() {
  spawn cpp_violation "$1" LP64 64 sandbox_start "$2" "$3" "$4" "$5"
  spawn cpp_violation "$1" ILP32 32 sandbox_start "$2" "$3" "$4" "$5"
  spawn cpp_violation "$1" ILP32-esp32 32 sandbox_start "$2" "$3" "$4" "$5" "${ESP32_CONFIG[@]}"
}

# ---------------------------------------------------------------------------
# mailbox-room (Process's mailbox_has_room, every input).
# The scaled quota compared strictly: a mailbox exactly at its quota refuses.
qm_room mailbox-room-quota-strict process.cc \
  "admit exactly representable totals within the scaled quota" \
  "used + added <= quota * factor" "used + added < quota * factor"
# A negative addition admitted (the check of `added` dropped).
qm_room mailbox-room-negative-added process.cc \
  "admit exactly representable totals within the scaled quota" \
  "if (used < 0 || added < 0 || added > INTPTR_MAX - used) return false;" \
  "if (used < 0 || added > INTPTR_MAX - used) return false;"

# ---------------------------------------------------------------------------
# mailbox-removal (Process::remove_first_message: lock, unlink, refund,
# destruction).
# The head read through the public, locking peek_message while the mailbox
# lock is held: the non-recursive mutex taken twice.
qm_removal mailbox-removal-relock process.cc \
  "acquire the process mailbox mutex" \
  "  Message* message = messages_.remove_first();" \
  "  Message* message = peek_message();
  messages_.remove_first();"
# has_messages without its negation: an empty mailbox reports a message.
qm_removal mailbox-removal-has-messages-inverted process.cc \
  "empty mailbox has no observable head" \
  "return !messages_.is_empty();" "return messages_.is_empty();"
# A defensive emptiness check through the public has_messages before the
# removal's own lock: two acquisitions (and a window between them).
qm_removal mailbox-removal-double-lock process.cc \
  "each observation and removal holds one lock" \
  "void Process::remove_first_message() {
  Locker locker" \
  "void Process::remove_first_message() {
  if (!has_messages()) return;
  Locker locker"
# Every dequeued notification leaked, also one whose owner is gone.
qm_removal mailbox-removal-notify-leaked process.cc \
  "destroy exactly the released head" \
  "if (!static_cast<ObjectNotifyMessage*>(message)->mark_dequeued()) return;" \
  "static_cast<ObjectNotifyMessage*>(message)->mark_dequeued();
    return;"
# A notification handed back to its owner still marked queued (its owner
# would never queue it again).
qm_removal mailbox-removal-still-queued messaging.h \
  "return a detached notification to its owner" \
  "queued_ = false;
    return notifier_ == null;" \
  "return notifier_ == null;"
# The head's bytes not refunded.
qm_removal mailbox-removal-bytes-refund process.cc \
  "refund the head's exact charges once" \
  "mailbox_bytes_ -= size;" "mailbox_bytes_ -= 0;"
# The head destroyed after the lock's scope (a shortened critical section).
qm_removal mailbox-removal-delete-unlocked process.cc \
  "unlink the head before destroying it under the mailbox lock" \
  "  Locker locker(OS::process_mutex());
  ASSERT(!messages_.is_empty());
  Message* message = messages_.remove_first();
  if (message->is_object_notify()) {
    if (!static_cast<ObjectNotifyMessage*>(message)->mark_dequeued()) return;
  } else if (message->is_system()) {
    SystemMessage* system = static_cast<SystemMessage*>(message);
    word size = system->size();
    mailbox_count_--;
    mailbox_bytes_ -= size;
    uncharge_simulated_message_locked(system, size);
    if (system->is_restricted()) {
      restricted_count_--;
      restricted_bytes_ -= size;
      // The sender group's share: admission charged the message to it.
      SenderShare** link = find_share_locked(system->gid());
      SenderShare* share = *link;
      ASSERT(share != null && share->count > 0 && share->bytes >= size);
      if (share != null) {
        share->count--;
        share->bytes -= size;
        // The group's last message here: the share goes with it.
        if (share->count == 0) {
          *link = share->next;
          delete share;
        }
      }
    }
  }
  delete message;" \
  "  Message* message;
  { Locker locker(OS::process_mutex());
    ASSERT(!messages_.is_empty());
    message = messages_.remove_first();
    if (message->is_object_notify()) {
      if (!static_cast<ObjectNotifyMessage*>(message)->mark_dequeued()) return;
    } else if (message->is_system()) {
      SystemMessage* system = static_cast<SystemMessage*>(message);
      word size = system->size();
      mailbox_count_--;
      mailbox_bytes_ -= size;
      uncharge_simulated_message_locked(system, size);
      if (system->is_restricted()) {
        restricted_count_--;
        restricted_bytes_ -= size;
        // The sender group's share: admission charged the message to it.
        SenderShare** link = find_share_locked(system->gid());
        SenderShare* share = *link;
        ASSERT(share != null && share->count > 0 && share->bytes >= size);
        if (share != null) {
          share->count--;
          share->bytes -= size;
          // The group's last message here: the share goes with it.
          if (share->count == 0) {
            *link = share->next;
            delete share;
          }
        }
      }
    }
  }
  delete message;"
# The lock taken late, after the head is unlinked (it survived until
# mailbox_removal.cc checked the state at the removal's acquisition).
qm_removal mailbox-removal-late-lock process.cc \
  "take the mailbox lock before changing the queue or the counters" \
  "  Locker locker(OS::process_mutex());
  ASSERT(!messages_.is_empty());
  Message* message = messages_.remove_first();" \
  "  ASSERT(!messages_.is_empty());
  Message* message = messages_.remove_first();
  Locker locker(OS::process_mutex());"

# ---------------------------------------------------------------------------
# mailbox-delivery (Process::_append_message(SystemMessage*, reply_to)).
# The floor's empty-mailbox exception asked through the public, locking
# has_messages from the locked admission: the mutex taken twice.
qm_delivery mailbox-delivery-relock process.cc \
  "enter the process mailbox mutex" \
  "if (!system->is_restricted() && mailbox_count_ == 0) return true;" \
  "if (!system->is_restricted() && !has_messages()) return true;"
# One message beyond the receiver's count quota admitted. The same
# mutation also lets mailbox_count_ overflow at INTPTR_MAX, which comes
# first in program order; whether the solver's model shows that or the
# expected claim changed with the mailbox shares (2026-12-29): judged per
# claim (--multi-property, mc-verdict.sh).
qm_delivery mailbox-delivery-count-quota process.cc \
  "admit exactly when mailbox and requested reply grant permit, retaining ownership on rejection" \
  "mailbox_has_room(mailbox_count_, 1, quotas.max_mailbox_messages, factor)" \
  "mailbox_has_room(mailbox_count_, 0, quotas.max_mailbox_messages, factor)" \
  --multi-property
# The hosts' floor test of a queued message without its size (the device's
# test, where the message is allocated already; the ESP32 configuration's
# mutant is mailbox-delivery-esp32-floor in run.sh). The hosts' branch: LP64,
# ILP32 and the devices' ABI.
for qm_config in "LP64 64" "ILP32 32" "ILP32-abi 32"; do
  read -r -a qm_words <<< "$qm_config"
  qm_abi=()
  [ "${qm_words[0]}" = ILP32-abi ] && qm_abi=("${DEVICE_ABI_FLAGS[@]}")
  spawn cpp_violation mailbox-delivery-host-floor "${qm_words[@]}" mailbox_delivery process.cc \
    "admit exactly when mailbox and requested reply grant permit, retaining ownership on rejection" \
    "bool allowed = free >= floor && free - floor >= size;" "bool allowed = free >= floor;" \
    --unwind 4 "${qm_abi[@]}"
  # The simulated system heap charged for every admitted message, not only
  # the floor-charged ones (the hosts' simulation only).
  spawn cpp_violation mailbox-delivery-sim-charge "${qm_words[@]}" mailbox_delivery process.cc \
    "charge an admitted message to the simulated system heap exactly when it is floor-charged" \
    "if (Flags::sandbox_system_heap > 0 && is_floor_charged(system)) simulated_sandbox_bytes += size;" \
    "if (Flags::sandbox_system_heap > 0) simulated_sandbox_bytes += size;" \
    --unwind 4 "${qm_abi[@]}"
done
# The reply grant taken before the floor's admission: a request the floor
# refuses keeps its grant.
qm_delivery mailbox-delivery-grant-early process.cc \
  "publish a new reply grant only with a delivered request" \
  "  if (room) room = message_floor_allows_locked(system, size);" \
  "  if (room && reply_to >= 0 && !group_->grant_send_to(reply_to)) return false;
  if (room) room = message_floor_allows_locked(system, size);"
# A new grant stored in the first slot, over an existing grant.
qm_delivery mailbox-delivery-grant-slot process_group.cc \
  "preserve every existing grant" \
  "grants_[grants_count_++] = pid;" \
  "grants_[0] = pid;
  grants_count_++;"
# A restricted sender's bytes not charged to the restricted counter.
qm_delivery mailbox-delivery-restricted-uncharged process.cc \
  "charge both counters exactly once for each applicable quota on admission" \
  "share->bytes += size;" "share->bytes += 0;"
# The FIFO's tail not advanced by an append (src/linked.h).
qm_delivery mailbox-delivery-tail-stale linked.h \
  "append only the accepted message at the tail, preserving the old head" \
  "      tail_->insert_after(entry);
      tail_ = entry;" \
  "      tail_->insert_after(entry);"
# The lock's scope closed before the admission (a misplaced brace).
qm_delivery mailbox-delivery-early-unlock process.cc \
  "complete grant publication, mailbox charging and FIFO insertion before unlocking" \
  "  Locker locker(OS::process_mutex());
  return append_system_message_locked(system, reply_to);" \
  "  { Locker locker(OS::process_mutex()); }
  return append_system_message_locked(system, reply_to);"
# The lock taken late, after the admission charged and linked the message
# (it survived until mailbox_delivery.cc checked the state at the
# acquisition).
qm_delivery mailbox-delivery-late-lock process.cc \
  "admit and charge only under the mailbox lock" \
  "  Locker locker(OS::process_mutex());
  return append_system_message_locked(system, reply_to);" \
  "  bool admitted = append_system_message_locked(system, reply_to);
  Locker locker(OS::process_mutex());
  return admitted;"
# The device's free-heap read of another capability (internal memory, not
# the 8-bit capable heap the VM allocates from): device_esp32.h's contract.
# The ESP32 configuration only (the hosts simulate the system heap).
spawn cpp_violation mailbox-delivery-esp32-caps ILP32-esp32 32 mailbox_delivery process.cc \
  "the floor reads the free 8-bit capable system heap" \
  "heap_caps_get_free_size(MALLOC_CAP_8BIT)" "heap_caps_get_free_size(MALLOC_CAP_INTERNAL)" \
  "${ESP32_CONFIG[@]}" --unwind 4

# ---------------------------------------------------------------------------
# mailbox-quota-step, mailbox-quota-notice, mailbox-quota-run (the mailbox
# invariant). run.sh has mailbox-quota-restricted-room and
# mailbox-quota-refund at LP64 and ILP32 (the refund in the ESP32
# configuration too, with its options before --unwind), and
# mailbox-quota-notice-allowance and mailbox-quota-run-refund in the ESP32
# configuration only: here their other configurations.
spawn cpp_violation mailbox-quota-restricted-room ILP32-esp32 32 mailbox_quota_step process.cc \
  "the restricted senders' messages stay within the restricted quotas" \
  "mailbox_has_room(used_count, 1," "mailbox_has_room(used_count, 0," -DCXXV_STEP_OPERATION=0 --unwind 4 "${ESP32_CONFIG[@]}"
qm_notice mailbox-quota-notice-allowance process.cc \
  "the mailbox stays within the receiver's quotas and the error replies' allowance" \
  "mailbox_count_ >= count_quota * factor + REPLY_NOTICE_ALLOWANCE) {" "false) {"
# The base case's refund mutant takes the share's count (two operations
# free a share before a second removal could show its bytes;
# mailbox-quota-refund, the inductive step, keeps the bytes).
spawn cpp_violation mailbox-quota-run-refund LP64 64 mailbox_quota_run process.cc \
  "the counters are the charges of the queued messages" \
  "share->count--;" "share->count -= 0;" --unwind 5
spawn cpp_violation mailbox-quota-run-refund ILP32 32 mailbox_quota_run process.cc \
  "the counters are the charges of the queued messages" \
  "share->count--;" "share->count -= 0;" --unwind 5
# A message of negative size admitted (mailbox_has_room's check of the
# addition dropped): the step and the base case.
qm_step 0 mailbox-quota-step-negative-size process.cc \
  "queue only system messages of nonnegative size" \
  "if (used < 0 || added < 0 || added > INTPTR_MAX - used) return false;" \
  "if (used < 0 || added > INTPTR_MAX - used) return false;"
qm_run mailbox-quota-run-negative-size process.cc \
  "queue only system messages of nonnegative size" \
  "if (used < 0 || added < 0 || added > INTPTR_MAX - used) return false;" \
  "if (used < 0 || added > INTPTR_MAX - used) return false;"
# The bytes compared with the receiver's count quota (the wrong field).
qm_step 0 mailbox-quota-step-bytes-quota-field process.cc \
  "the mailbox stays within the receiver's quotas and the error replies' allowance" \
  "mailbox_has_room(mailbox_bytes_, size, quotas.max_mailbox_bytes, factor)" \
  "mailbox_has_room(mailbox_bytes_, size, quotas.max_mailbox_messages, factor)"
qm_run mailbox-quota-run-bytes-quota-field process.cc \
  "the mailbox stays within the receiver's quotas and the error replies' allowance" \
  "mailbox_has_room(mailbox_bytes_, size, quotas.max_mailbox_bytes, factor)" \
  "mailbox_has_room(mailbox_bytes_, size, quotas.max_mailbox_messages, factor)"

# ---------------------------------------------------------------------------
# mailbox-sender-budget (the shares of messaging-restricted senders, one per
# sender group and receiver, across two receivers and two sender groups;
# freed with the group's last queued message).
# A share not charged with its admitted message.
qm_sender_budget mailbox-sender-budget-uncharged process.cc \
  "admit each sender group against its own share of each receiver" \
  "    share->count++;
    share->bytes += size;" \
  "    share->bytes += size;"
# A share not refunded when its message is removed: it is never freed.
qm_sender_budget mailbox-sender-budget-unrefunded process.cc \
  "refund and free the shares as queued messages drain" \
  "        share->count--;
        share->bytes -= size;" \
  "        share->bytes -= size;"
# A share unlinked but not freed with its group's last message. ESBMC names
# the leaked object by its allocation; several shares leak, and which one
# it reports first can change with the harness and the sources (round 1:
# dynamic_4_value at LP64, dynamic_2_value at 32 bits; with the restricted
# totals dynamic_4_value at every configuration). --multi-property would
# judge each claim on its own, but ran out of the 4 GB (tried with the
# send-after-free step in this harness).
qm_sender_budget mailbox-sender-budget-leak process.cc \
  "dereference failure: forgotten memory: dynamic_4_value" \
  "          *link = share->next;
          delete share;" \
  "          *link = share->next;"
# A sender group's share kept after its last message here was removed (not
# unlinked, not freed): the group's next message is charged to the kept
# share, not to a new one (mailbox-sender-budget-again: the after-free
# step's claim). The drain's claim, "refund and free the shares as queued
# messages drain", and the step's other claim, "free the new share with its
# message", can come first and are rechecked away (mc-verdict.sh): the base
# job sees the kept share too. The drain's claim checks every counter and
# list that outlives the drain (the FIFOs, the shares, the restricted
# totals; the mailbox counters do not change an admission at the harness's
# receivers without quotas): a mutant that only the after-free step catches
# would need state it leaves out, and none was found.
spawn cpp_violation mailbox-sender-budget-again-kept-share LP64 64 mailbox_sender_budget process.cc \
  "admit a sender group again with a new share after its last one was freed" \
  "        if (share->count == 0) {" "        if (false) {" \
  -DCXXV_SEND_AFTER_FREE --unwind 4 --memory-leak-check
spawn cpp_violation mailbox-sender-budget-again-kept-share ILP32 32 mailbox_sender_budget process.cc \
  "admit a sender group again with a new share after its last one was freed" \
  "        if (share->count == 0) {" "        if (false) {" \
  -DCXXV_SEND_AFTER_FREE --unwind 4 --memory-leak-check
# The share looked up without its group: every sender group uses the last
# share of a mailbox, so one group's messages take another's room (the
# lockout of one count over all restricted senders).
qm_sender_budget mailbox-sender-budget-shared process.cc \
  "admit each sender group against its own share of each receiver" \
  "while (*link != null && (*link)->gid != gid) link = &(*link)->next;" \
  "while (*link != null && (*link)->next != null) link = &(*link)->next;"
# A share bounded by its sender's quota alone, not also by the receiver's:
# one sender group could fill a bounded mailbox and lock the others out.
qm_step 0 mailbox-quota-share-receiver-cap process.cc \
  "the restricted senders' messages stay within the restricted quotas" \
  "  if (receiver_quota > 0 && (sender_quota <= 0 || receiver_quota < sender_quota)) return receiver_quota;" ""
qm_delivery mailbox-delivery-share-receiver-cap process.cc \
  "admit exactly when mailbox and requested reply grant permit, retaining ownership on rejection" \
  "  if (receiver_quota > 0 && (sender_quota <= 0 || receiver_quota < sender_quota)) return receiver_quota;" ""
# The restricted senders together bounded by RECEIVER_FACTOR times the
# receiver's quota, not RECEIVER_FACTOR - 1: groups whose shares are each
# within the receiver's quota fill the whole mailbox and trusted senders
# are dropped (the step's rest holds further groups' messages).
qm_step 0 mailbox-quota-aggregate-factor process.cc \
  "the restricted senders together stay within RECEIVER_FACTOR - 1 times the receiver's quotas" \
  "room = room && mailbox_has_room(restricted_count_, 1, quotas.max_mailbox_messages, factor - 1) &&" \
  "room = room && mailbox_has_room(restricted_count_, 1, quotas.max_mailbox_messages, factor) &&"
# A system message without a reply grant (Process::_append_message(Message*))
# queued without its admission: not charged, and past every quota. The
# operation -notify (CXXV_STEP_OPERATION=1) is the only one that reaches it.
# Judged per claim (--multi-property): at LP64 the unadmitted message of
# negative size comes first in program order (ILP32 reported the counters).
qm_step 1 mailbox-quota-step-notify-unadmitted process.cc \
  "the counters are the charges of the queued messages" \
  "    return append_system_message_locked(static_cast<SystemMessage*>(message), -1);" \
  "    messages_.append(message);
    return true;" \
  --multi-property
# The restricted senders' bytes not bounded together. The mutation also
# lets restricted_bytes_ overflow, which at LP64 can come first in program
# order (with the real SystemMessage constructor, on integrate/hardening-r2):
# judged per claim (--multi-property), as mailbox-delivery-count-quota.
qm_delivery mailbox-delivery-aggregate-bytes process.cc \
  "admit exactly when mailbox and requested reply grant permit, retaining ownership on rejection" \
  "        mailbox_has_room(restricted_bytes_, size, quotas.max_mailbox_bytes, factor - 1);" \
  "        true;" \
  --multi-property
# The restricted total not refunded when a restricted message is removed.
qm_run mailbox-quota-run-aggregate-unrefunded process.cc \
  "the counters are the charges of the queued messages" \
  "      restricted_count_--;" ""
# A share allocated for every restricted message, not only for its group's
# first one here: the existing share is replaced by a new, empty one (its
# charges lost). Judged per claim (--multi-property): a failed allocation
# of the needless share also refuses the message, which "admit exactly
# when ..." reports.
qm_delivery mailbox-delivery-share-every-message process.cc \
  "allocate a share only for a sender group's first message that the quotas and the floor admit" \
  "  if (link != null && *link == null) {" "  if (link != null) {" \
  --multi-property
# A failed share allocation admits the message (dead code to every job
# before the delivery harness made the nothrow allocation fail).
qm_delivery mailbox-delivery-share-oom-admitted process.cc \
  "admit exactly when mailbox and requested reply grant permit, retaining ownership on rejection" \
  "    if (added == null) return false;" "    if (added == null) return true;"
# A restricted sender admitted one message beyond its quota: the base case.
qm_run mailbox-quota-run-restricted-room process.cc \
  "the restricted senders' messages stay within the restricted quotas" \
  "mailbox_has_room(used_count, 1," "mailbox_has_room(used_count, 0,"
# The error reply's bytes not charged (CXXV_REPLY_NOTICE).
qm_notice mailbox-quota-notice-uncharged process.cc \
  "the counters are the charges of the queued messages" \
  "  mailbox_bytes_ += size;
  charge_simulated_message_locked(notice, size);" \
  "  charge_simulated_message_locked(notice, size);"
spawn cpp_violation mailbox-quota-notice-uncharged ILP32-esp32 32 mailbox_quota_step process.cc \
  "the counters are the charges of the queued messages" \
  "  mailbox_bytes_ += size;
  charge_simulated_message_locked(notice, size);" \
  "  charge_simulated_message_locked(notice, size);" -DCXXV_REPLY_NOTICE --unwind 4 "${ESP32_CONFIG[@]}"
# The count of a new process's mailbox without its initializer.
qm_run mailbox-quota-run-uninitialized process.h \
  "a new process has an empty mailbox and zero counters" \
  "word mailbox_count_ = 0;" "word mailbox_count_;"
# An object notification queued at the head instead of the tail.
qm_run mailbox-quota-run-notify-prepend process.cc \
  "the FIFO's head is the oldest queued message" \
  "  messages_.append(message);
  return true;" \
  "  messages_.prepend(message);
  return true;"
# has_messages from the system messages' counter (notifications missed).
qm_run mailbox-quota-run-has-messages-count process.cc \
  "the FIFO holds the queued messages" \
  "return !messages_.is_empty();" "return mailbox_count_ > 0;"

# ---------------------------------------------------------------------------
# heap-quota families (heap_quota_step, heap_quota_run; run.sh has the
# mutants of the invariant's main properties and of the floor).
for qm_config in "LP64 64" "ILP32 32" "ILP32-esp32 32"; do
  read -r -a qm_words <<< "$qm_config"
  if [ "${qm_words[0]}" = ILP32-esp32 ]; then
    qm_grow=("${ESP32_CONFIG[@]}" -DCXXV_HEAP_OPS=1 --unwind 3)
  else
    qm_grow=(-DCXXV_HEAP_OPS=1 --unwind 3)
  fi
  # A promotion chunk not rounded up to whole pages (heap_quota.h S2's
  # precondition: the page provider takes page multiples).
  spawn heap_quota_mutant heap-quota-grow-partial-page "${qm_words[@]}" heap_quota_step \
    third_party/dartino/object_memory_mark_sweep.cc "install whole pages" \
    "return Utils::round_up(Utils::max(size + overhead, preferred_pages), TOIT_PAGE_SIZE);" \
    "return Utils::max(size + overhead, preferred_pages);" "${qm_grow[@]}"
done
for qm_config in "LP64 64" "ILP32 32" "ILP32-4k 32"; do
  read -r -a qm_words <<< "$qm_config"
  qm_pages=()
  [ "${qm_words[0]}" = ILP32-4k ] && qm_pages=(-DTOIT_HOST_SMALL_PAGES)
  # ByteArray::neuter returning the buffer's address read after it cleared
  # it: the message gets null, the buffer leaks.
  spawn heap_quota_mutant heap-quota-refund-neuter-address "${qm_words[@]}" heap_quota_step objects_runtime.cc \
    "transfer the owned buffer" \
    "return bytes.address();" "return _external_address();" \
    "${qm_pages[@]}" -DCXXV_HEAP_OPS=4 --unwind 3
done
# The base case (heap_quota_run), at the hosts' ILP32 and in the ESP32
# configuration (LP64: the family's job alone takes 1900 s of CPU; its
# configuration class has heap-quota-run-pending and -first-limit). Measured
# 2026-12-03 at load 3 to 4: 75 to 115 s of CPU each (fast), peak 2.3 to
# 3.4 GB virtual: a 5 GB cap, as heap-quota-run-pending/ILP32-4k's.
for qm_job in quota-unit charge-lost gc-limit-doubled past-limit; do
  fast_cap "heap-quota-run-$qm_job/ILP32" 5
  fast_cap "heap-quota-run-$qm_job/ILP32-esp32" 5
done
for qm_config in "ILP32 32" "ILP32-esp32 32"; do
  read -r -a qm_words <<< "$qm_config"
  qm_esp=()
  [ "${qm_words[0]}" = ILP32-esp32 ] && qm_esp=("${ESP32_CONFIG[@]}")
  # The policy's quota taken as KB (installed divided by 1024).
  spawn heap_quota_mutant heap-quota-run-quota-unit "${qm_words[@]}" heap_quota_run process.cc \
    "a new heap holds its initial page and the policy's quota" \
    "object_heap_.set_max_heap_size(max_heap);" "object_heap_.set_max_heap_size(max_heap / KB);" \
    "${qm_esp[@]}" --unwind 4
  # An external registration not charged to the heap's counter.
  spawn heap_quota_mutant heap-quota-run-charge-lost "${qm_words[@]}" heap_quota_run heap.cc \
    "the external counter is the sum of the live registrations" \
    "external_memory_.fetch_add(static_cast<uword>(size));" "external_memory_.fetch_add(0);" \
    "${qm_esp[@]}" --unwind 4
  # The collection's hard limit for the rest of the primitive doubled like
  # the pending limit, above the quota.
  spawn heap_quota_mutant heap-quota-run-gc-limit-doubled "${qm_words[@]}" heap_quota_run heap.cc \
    "the limits stay within the quota" \
    "    limit_ = max_heap_size_;" "    limit_ = doubled_heap_limit(max_heap_size_);" \
    "${qm_esp[@]}" --unwind 4
  # One allocation admitted a page past the limit.
  spawn heap_quota_mutant heap-quota-run-past-limit "${qm_words[@]}" heap_quota_run heap.cc \
    "the heap stays within its quota" \
    "return limit_ - static_cast<word>(total);" "return limit_ - static_cast<word>(total) + (limit_ - static_cast<word>(total) <= INTPTR_MAX - TOIT_PAGE_SIZE ? TOIT_PAGE_SIZE : 0);" \
    "${qm_esp[@]}" --unwind 4
done
# The device's free-heap read of another capability, at the floor's growth
# step (device_esp32.h's contract; ESP32 configuration only).
spawn heap_quota_mutant heap-quota-floor-grow-esp32-caps ILP32-esp32 32 heap_quota_step process.cc \
  "the floor reads the free 8-bit capable system heap" \
  "heap_caps_get_free_size(MALLOC_CAP_8BIT)" "heap_caps_get_free_size(MALLOC_CAP_INTERNAL)" \
  -DCXXV_HEAP_FLOOR "${ESP32_CONFIG[@]}" -DCXXV_HEAP_OPS=1 --unwind 3

# ---------------------------------------------------------------------------
# sandbox-start (Process::sandbox_start_check). run.sh has
# sandbox-start-no-damper at LP64 only and sandbox-start-mark-overflow at
# ILP32 only (a 32-bit host's -X flags: also ILP32-4k and ILP32-abi; not
# the device, whose Kconfig values are bounded).
spawn cpp_violation sandbox-start-no-damper ILP32 32 sandbox_start process.cc \
  "a start is delayed exactly while its program waits for its restart" \
  "  if (delay_us > 0) {" "  if (false) {"
spawn cpp_violation sandbox-start-no-damper ILP32-esp32 32 sandbox_start process.cc \
  "a start is delayed exactly while its program waits for its restart" \
  "  if (delay_us > 0) {" "  if (false) {" "${ESP32_CONFIG[@]}"
spawn cpp_violation sandbox-start-mark-overflow ILP32-4k 32 sandbox_start process.cc \
  "arithmetic overflow on add" \
  "const int64 mark = static_cast<int64>(floor) + sandbox_growth_headroom();" "const word mark = floor + sandbox_growth_headroom();" \
  -DTOIT_HOST_SMALL_PAGES
# The whole check under the process mutex, the damper's own lock left in
# place: the non-recursive mutex taken twice.
qm_start sandbox-start-nested-lock process.cc \
  "enter the process mutex" \
  "  if (floor <= 0) return SANDBOX_START_ALLOWED;
" \
  "  if (floor <= 0) return SANDBOX_START_ALLOWED;
  Locker outer(OS::process_mutex());
"
# The damper consulted before the floor's early return: a VM without a
# floor takes the lock and reads the clock.
qm_start sandbox-start-damper-first process.cc \
  "the start check changes no state" \
  "  const word floor = sandbox_heap_floor();
  if (floor <= 0) return SANDBOX_START_ALLOWED;
  // A start leaves the growth mark free (floor + growth headroom): a
  // sandbox started below it couldn't grow and would begin where its
  // messages are refused. (In 64 bits: two -X flags of a 32-bit host can
  // exceed a word together.)
  const int64 mark = static_cast<int64>(floor) + sandbox_growth_headroom();
  const word start = sandbox_start_bytes();
  word free = system_free_bytes();
  int64 delay_us;
  { Locker locker(OS::process_mutex());
    delay_us = sandbox_restart_damper.delay_us(program_id, OS::get_monotonic_time());
  }" \
  "  int64 delay_us;
  { Locker locker(OS::process_mutex());
    delay_us = sandbox_restart_damper.delay_us(program_id, OS::get_monotonic_time());
  }
  const word floor = sandbox_heap_floor();
  if (floor <= 0) return SANDBOX_START_ALLOWED;
  const int64 mark = static_cast<int64>(floor) + sandbox_growth_headroom();
  const word start = sandbox_start_bytes();
  word free = system_free_bytes();"
# The lock scope closed before the damper is read (the weak spot the
# quota area reported: the harness only counted acquisitions; it now
# asserts the damper's read under the process mutex).
qm_start sandbox-start-damper-unlocked process.cc \
  "read the restart damper under the process mutex" \
  "  { Locker locker(OS::process_mutex());
    delay_us = sandbox_restart_damper.delay_us(program_id, OS::get_monotonic_time());
  }" \
  "  { Locker locker(OS::process_mutex()); }
  delay_us = sandbox_restart_damper.delay_us(program_id, OS::get_monotonic_time());"
# The refusal's report reads the free heap again (the device's count may
# differ from the one the verdict used). The ESP32 configuration only (the
# hosts' read has no observable effect).
spawn cpp_violation sandbox-start-esp32-reread ILP32-esp32 32 sandbox_start process.cc \
  "the start check reads the free system heap once when there is a floor, else never" \
  "static_cast<int>(free / KB)" "static_cast<int>(system_free_bytes() / KB)" "${ESP32_CONFIG[@]}"

# ---------------------------------------------------------------------------
# process-blob-allocation (Process::allocate_byte_array, allocate_string,
# the core's entry points, AllocationManager). run.sh has
# process-blob-allocation-floor-ignored in the ESP32 configuration (the
# hosts have no floor in this job).
# An empty external array's buffer not padded (malloc(0) may return null).
qm_blob process-blob-allocation-no-padding process.h \
  "reserve the admitted storage, including padding for an empty external array" \
  "ptr_ = malloc(length == 0 ? 1 : length);" "ptr_ = malloc(length);"
# A published string's buffer not kept: the manager frees it.
qm_blob process-blob-allocation-kept-lost process.cc \
  "release the reserved bytes on header failure" \
  "  if (result != null) {
    allocation.keep_result();" \
  "  if (result != null) {"
# The padding charged to the quota.
qm_blob process-blob-allocation-padded-charge process.h \
  "charge the complete reservation" \
  "      process_->register_external_allocation(length);" \
  "      process_->register_external_allocation(length == 0 ? 1 : length);"
# The manager's size not recorded: its refund is 0.
qm_blob process-blob-allocation-size-unset process.h \
  "refund the same reservation" \
  "process_->register_external_allocation(length);
      size_ = length;" \
  "process_->register_external_allocation(length);"
# An internal string allocated with room for an external string's
# terminator.
qm_blob process-blob-allocation-internal-terminator process.cc \
  "pass the original length to internal allocation" \
  "object_heap()->allocate_internal_string(length)" "object_heap()->allocate_internal_string(length + 1)"
# An external string's terminator not written.
qm_blob process-blob-allocation-unterminated process.cc \
  "publish the terminated, charged buffer with disposal enabled" \
  "  memory[length] = '\\0';" ""
# An external string's payload not zero-filled before publishing.
qm_blob process-blob-allocation-string-unzeroed process.cc \
  "clear the admitted external string payload before publishing" \
  "  memset(memory, 0, length);" "  memset(memory, 1, length);"
# An internal byte array's length rounded up to words.
qm_blob process-blob-allocation-internal-rounded process.cc \
  "pass the original array length to internal allocation" \
  "object_heap()->allocate_internal_byte_array(length)" \
  "object_heap()->allocate_internal_byte_array(Utils::round_up(length, WORD_SIZE))"
# An external byte array published without disposal (its finalizer would
# not free the buffer).
qm_blob process-blob-allocation-not-disposed process.cc \
  "request a cleared, owned external array of the charged length" \
  "allocate_external_byte_array(length, memory, true)" "allocate_external_byte_array(length, memory, false)"
# The internal size bound off by one: a byte array of exactly the internal
# maximum placed outside. Its device run is with the devices' pages
# (ILP32-4k): in the ESP32 configuration the misplaced buffer reads the free
# heap first, and the job reports that (read the free system heap once ...).
for qm_config in "LP64 64" "ILP32 32" "ILP32-4k 32 -DTOIT_HOST_SMALL_PAGES"; do
  read -r -a qm_words <<< "$qm_config"
  spawn cpp_violation process-blob-allocation-internal-bound "${qm_words[@]:0:2}" process_blob_allocation process.cc \
    "select exactly the valid allocation path" \
    "if (force_external || length > ByteArray::max_internal_size_in_process()) {" \
    "if (force_external || length >= ByteArray::max_internal_size_in_process()) {" \
    --memory-leak-check "${qm_words[@]:2}"
done
# An internal string's success test inverted: the header allocated, null
# returned.
qm_blob process-blob-allocation-internal-result-inverted process.cc \
  "report allocation failure or the actual resulting header" \
  "    if (result != null) return result;" "    if (result == null) return result;"
# A failed header's buffer freed without its refund.
qm_blob process-blob-allocation-refund-lost process.h \
  "balance ownership and quota on every return" \
  "process_->unregister_external_allocation(size_);" ""
# The floor asked before the quota: a buffer the quota refuses still reads
# the free system heap (the ESP32 configuration: the hosts have no floor
# here).
spawn cpp_violation process-blob-allocation-esp32-floor-first ILP32-esp32 32 process_blob_allocation process.h \
  "read the free system heap once for a sandboxed external buffer" \
  "bool ok = always_allow_external_ || process_->should_allow_external_allocation(length);
    if (ok && !always_allow_external_ && !process_->sandbox_floor_allows(length)) {" \
  "bool floor_ok = always_allow_external_ || process_->sandbox_floor_allows(length);
    bool ok = always_allow_external_ || process_->should_allow_external_allocation(length);
    if (ok && !floor_ok) {" \
  --memory-leak-check "${ESP32_CONFIG[@]}"
# The device's free-heap read of another capability (device_esp32.h).
spawn cpp_violation process-blob-allocation-esp32-caps ILP32-esp32 32 process_blob_allocation process.cc \
  "the floor reads the free 8-bit capable system heap" \
  "heap_caps_get_free_size(MALLOC_CAP_8BIT)" "heap_caps_get_free_size(MALLOC_CAP_INTERNAL)" \
  --memory-leak-check "${ESP32_CONFIG[@]}"
