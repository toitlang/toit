// Copyright (C) 2026 Toit contributors.

// The mailbox invariant and the messages of mailbox_quota_step and
// mailbox_quota_run (included after the VM sources).

#pragma once

// What a message charges to its receiver's counters.
struct Charges {
  word count, bytes, restricted_count, restricted_bytes;
};

static Charges charges_of(Message* message) {
  Charges none = {0, 0, 0, 0};
  if (message == nullptr || !message->is_system()) return none;
  auto* system = static_cast<SystemMessage*>(message);
  word size = system->size();
  bool restricted = system->is_restricted();
  Charges result = {1, size, restricted ? 1 : 0, restricted ? size : 0};
  return result;
}

// The charges of any part of a mailbox: nonnegative, the restricted part
// inside the whole.
static bool charges_ok(Charges c) {
  return 0 <= c.restricted_count && c.restricted_count <= c.count &&
         0 <= c.restricted_bytes && c.restricted_bytes <= c.bytes;
}

static bool sum_fits(Charges a, Charges b) {
  return a.count <= INTPTR_MAX - b.count && a.bytes <= INTPTR_MAX - b.bytes;
}

static Charges sum(Charges a, Charges b) {
  Charges result = {a.count + b.count, a.bytes + b.bytes,
                    a.restricted_count + b.restricted_count, a.restricted_bytes + b.restricted_bytes};
  return result;
}

static bool same(Charges a, Charges b) {
  return a.count == b.count && a.bytes == b.bytes &&
         a.restricted_count == b.restricted_count && a.restricted_bytes == b.restricted_bytes;
}

static Charges counters(Process& p) {
  Charges result = {p.mailbox_count_, p.mailbox_bytes_, p.restricted_count_, p.restricted_bytes_};
  return result;
}

// The restricted part within the restricted quotas.
static bool quota_ok(Charges c, word qc, word qb) {
  return charges_ok(c) && c.restricted_count <= qc && c.restricted_bytes <= qb;
}

// The whole mailbox within the receiver's quotas and the error replies'
// allowance, where that bound is representable.
static bool total_ok(Charges c, word count_quota, word bytes_quota) {
  const word factor = PolicyQuotas::RECEIVER_FACTOR;
  const word allowance = Process::REPLY_NOTICE_ALLOWANCE;
  const word max_size = MessageEncoder::RPC_ERROR_REPLY_MAX_SIZE;
  bool count_bounded = count_quota > 0 && count_quota <= (INTPTR_MAX - allowance) / factor;
  bool bytes_bounded = bytes_quota > 0 && bytes_quota <= (INTPTR_MAX - allowance * max_size) / factor;
  return (!count_bounded || c.count <= count_quota * factor + allowance) &&
         (!bytes_bounded || c.bytes <= bytes_quota * factor + allowance * max_size);
}

// A system message as a sender sends it: a request, or a reply, of any
// size; from a messaging-restricted sender it carries that sender's quotas
// (the hypothesis: positive, at most qc and qb). With CXXV_REPLY_NOTICE a
// reply whose id the receiver decodes (encoded by the VM's encoder; any
// id: the quotas do not depend on it), so that its refusal makes an error
// reply; otherwise its data is null (queue_reply_notice_locked returns at
// its data check).
static SystemMessage* incoming_message(word qc, word qb) {
  bool reply = nondet_bool();
  uint8* data = nullptr;
#ifdef CXXV_REPLY_NOTICE
  reply = true;
  word encoded = 0;
  data = MessageEncoder::encode_rpc_error_reply(7, "", &encoded);
#endif
  auto* message = new SystemMessage(reply ? SYSTEM_RPC_REPLY : SYSTEM_RPC_REQUEST, 1, 2, data);
  CXXV_ASSUME(message != nullptr);
  message->set_size(nondet_word());
  if (nondet_bool()) {
    word max_count = nondet_word(), max_bytes = nondet_word();
    CXXV_ASSUME(0 < max_count && max_count <= qc && 0 < max_bytes && max_bytes <= qb);
    message->set_restricted(max_count, max_bytes);
  }
  return message;
}

// An object notification, as a resource sends it.
static ObjectNotifyMessage* notify_message() {
  auto* notify = new ObjectNotifyMessage(nullptr);
  CXXV_ASSUME(notify != nullptr);
  return notify;
}
