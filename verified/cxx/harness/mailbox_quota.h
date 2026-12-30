// Copyright (C) 2026 Toit contributors.

// The mailbox invariant and the messages of mailbox_quota_step and
// mailbox_quota_run (included after the VM sources).

#pragma once

// The messaging-restricted sender groups of these harnesses: gids 1 and 2
// (SHARE_GIDS), so that a mailbox holds up to two shares. In
// mailbox_quota_step the rest of the mailbox (behind the head) may also
// hold messages of further groups; they count only in the restricted total
// (restricted_count, restricted_bytes: Process::restricted_count_ and
// restricted_bytes_), and their shares are left out of the list: the
// operations on gid 1 and 2 only walk past them (the two orders of two
// shares cover that walk) and never remove them (they are not the head).
// What a third group in the list could do that two cannot, and is
// therefore argued, not checked: be passed over twice by
// find_share_locked before the share it looks for, and be unlinked from
// between two others (*link = share->next with link a middle node's
// next); both are the same statements the two-share lists run with one
// node fewer. The aggregate bound needs more than two groups to bind (two
// shares capped at the receiver's quota hold at most 2 x it, the bound is
// 3 x it): that is why the step's rest holds further groups' messages.
static const int SHARE_GIDS = 2;

// What a message charges to its receiver's counters: one message and its
// size to the whole mailbox, and, from a messaging-restricted sender, the
// same to the restricted total and to the share of the sender's group
// (share_count[gid - 1], share_bytes[gid - 1]).
struct Charges {
  word count, bytes;
  word share_count[SHARE_GIDS], share_bytes[SHARE_GIDS];
  word restricted_count, restricted_bytes;
};

static Charges no_charges() {
  Charges result = {0, 0, {0, 0}, {0, 0}, 0, 0};
  return result;
}

static Charges charges_of(Message* message) {
  Charges result = no_charges();
  if (message == nullptr || !message->is_system()) return result;
  auto* system = static_cast<SystemMessage*>(message);
  word size = system->size();
  result.count = 1;
  result.bytes = size;
  if (system->is_restricted()) {
    // The harnesses' restricted messages come from gid 1 or 2.
    int k = system->gid() == 1 ? 0 : 1;
    result.share_count[k] = 1;
    result.share_bytes[k] = size;
    result.restricted_count = 1;
    result.restricted_bytes = size;
  }
  return result;
}

// The charges of any part of a mailbox: nonnegative, the shares inside the
// restricted total and that inside the whole, a share without messages
// empty, and so the further groups' part of the total.
static bool charges_ok(Charges c) {
  if (c.count < 0 || c.bytes < 0) return false;
  for (int k = 0; k < SHARE_GIDS; k++) {
    if (c.share_count[k] < 0 || c.share_bytes[k] < 0) return false;
    if (c.share_count[k] == 0 && c.share_bytes[k] != 0) return false;
  }
  if (c.restricted_count < 0 || c.restricted_bytes < 0) return false;
  if (c.restricted_count > c.count || c.restricted_bytes > c.bytes) return false;
  if (c.share_count[0] > c.restricted_count - c.share_count[1] ||
      c.share_bytes[0] > c.restricted_bytes - c.share_bytes[1]) {
    return false;
  }
  word others_count = c.restricted_count - c.share_count[0] - c.share_count[1];
  word others_bytes = c.restricted_bytes - c.share_bytes[0] - c.share_bytes[1];
  return others_count != 0 || others_bytes == 0;
}

static bool sum_fits(Charges a, Charges b) {
  return a.count <= INTPTR_MAX - b.count && a.bytes <= INTPTR_MAX - b.bytes;
}

static Charges sum(Charges a, Charges b) {
  Charges result = {a.count + b.count, a.bytes + b.bytes,
                    {a.share_count[0] + b.share_count[0], a.share_count[1] + b.share_count[1]},
                    {a.share_bytes[0] + b.share_bytes[0], a.share_bytes[1] + b.share_bytes[1]},
                    a.restricted_count + b.restricted_count, a.restricted_bytes + b.restricted_bytes};
  return result;
}

static bool same(Charges a, Charges b) {
  return a.count == b.count && a.bytes == b.bytes &&
         a.share_count[0] == b.share_count[0] && a.share_bytes[0] == b.share_bytes[0] &&
         a.share_count[1] == b.share_count[1] && a.share_bytes[1] == b.share_bytes[1] &&
         a.restricted_count == b.restricted_count && a.restricted_bytes == b.restricted_bytes;
}

// The list of shares of a mailbox: at most one share per group of gid 1
// or 2, each with a queued message (a share is freed with its group's last
// message).
static bool shares_ok(Process& p) {
  bool seen[SHARE_GIDS] = {false, false};
  SenderShare* share = p.shares_;
  for (int i = 0; i <= SHARE_GIDS; i++) {
    if (share == nullptr) return true;
    if (share->gid != 1 && share->gid != 2) return false;
    int k = share->gid - 1;
    if (seen[k] || share->count <= 0) return false;
    seen[k] = true;
    share = share->next;
  }
  return false;
}

static SenderShare* share_of(Process& p, int gid) {
  SenderShare* share = p.shares_;
  for (int i = 0; i < SHARE_GIDS; i++) {
    if (share == nullptr || share->gid == gid) return share;
    share = share->next;
  }
  return share != nullptr && share->gid == gid ? share : nullptr;
}

// The counters of a mailbox whose shares are shares_ok.
static Charges counters(Process& p) {
  Charges result = no_charges();
  result.count = p.mailbox_count_;
  result.bytes = p.mailbox_bytes_;
  result.restricted_count = p.restricted_count_;
  result.restricted_bytes = p.restricted_bytes_;
  for (int k = 0; k < SHARE_GIDS; k++) {
    SenderShare* share = share_of(p, k + 1);
    if (share != nullptr) {
      result.share_count[k] = share->count;
      result.share_bytes[k] = share->bytes;
    }
  }
  return result;
}

// The shares as a mailbox with charges [c] has them, in either order, and
// the restricted total.
static void install_shares(Process& p, Charges c) {
  p.restricted_count_ = c.restricted_count;
  p.restricted_bytes_ = c.restricted_bytes;
  SenderShare* shares[SHARE_GIDS] = {nullptr, nullptr};
  for (int k = 0; k < SHARE_GIDS; k++) {
    if (c.share_count[k] == 0) continue;
    shares[k] = new SenderShare();
    CXXV_ASSUME(shares[k] != nullptr);
    shares[k]->gid = k + 1;
    shares[k]->count = c.share_count[k];
    shares[k]->bytes = c.share_bytes[k];
    shares[k]->next = nullptr;
  }
  bool second_first = nondet_bool();
  SenderShare* first = shares[second_first ? 1 : 0];
  SenderShare* second = shares[second_first ? 0 : 1];
  if (first == nullptr) {
    p.shares_ = second;
  } else {
    first->next = second;
    p.shares_ = first;
  }
}

// Each share within its group's quotas (every restricted message carries
// quotas 0 < max_count <= qc, 0 < max_bytes <= qb) and within the
// receiver's quotas when it has them: one group takes at most a
// RECEIVER_FACTOR-th of a bounded mailbox.
static bool quota_ok(Charges c, word qc, word qb, word count_quota, word bytes_quota) {
  if (!charges_ok(c)) return false;
  for (int k = 0; k < SHARE_GIDS; k++) {
    if (c.share_count[k] > qc || c.share_bytes[k] > qb) return false;
    if (count_quota > 0 && c.share_count[k] > count_quota) return false;
    if (bytes_quota > 0 && c.share_bytes[k] > bytes_quota) return false;
  }
  return true;
}

// All restricted senders together within (RECEIVER_FACTOR - 1) times the
// receiver's quotas, where it has them and that bound is representable:
// the rest of the mailbox stays for trusted senders.
static bool aggregate_ok(Charges c, word count_quota, word bytes_quota) {
  const word factor = PolicyQuotas::RECEIVER_FACTOR - 1;
  bool count_bounded = count_quota > 0 && count_quota <= INTPTR_MAX / factor;
  bool bytes_bounded = bytes_quota > 0 && bytes_quota <= INTPTR_MAX / factor;
  return (!count_bounded || c.restricted_count <= count_quota * factor) &&
         (!bytes_bounded || c.restricted_bytes <= bytes_quota * factor);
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
// size; from a messaging-restricted sender (of gid 1 or 2) it carries that
// sender's quotas (the hypothesis: positive, at most qc and qb). With
// CXXV_REPLY_NOTICE a reply whose id the receiver decodes (encoded by the
// VM's encoder; any id: the quotas do not depend on it), so that its
// refusal makes an error reply; otherwise its data is null
// (queue_reply_notice_locked returns at its data check).
static SystemMessage* incoming_message(word qc, word qb) {
  bool reply = nondet_bool();
  uint8* data = nullptr;
#ifdef CXXV_REPLY_NOTICE
  reply = true;
  word encoded = 0;
  data = MessageEncoder::encode_rpc_error_reply(7, "", &encoded);
#endif
  int gid = nondet_bool() ? 1 : 2;
  auto* message = new SystemMessage(reply ? SYSTEM_RPC_REPLY : SYSTEM_RPC_REQUEST, gid, 2, data);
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
