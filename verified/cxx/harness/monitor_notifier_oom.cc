// Copyright (C) 2026 Toit contributors.
//
// This library is free software; you can redistribute it and/or
// modify it under the terms of the GNU Lesser General Public
// License as published by the Free Software Foundation; version
// 2.1 only.
//
// This library is distributed in the hope that it will be useful,
// but WITHOUT ANY WARRANTY; without even the implied warranty of
// MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the GNU
// Lesser General Public License for more details.
//
// The license can be found in the file `LICENSE` in the top level
// directory of this repository.

// The retry rule of events.register_monitor_notifier (oom_clean.h,
// CONTRACTS.toml [prim_retry]), end to end: the primitive's body
// (src/primitive_events.cc) with the real EventSource::update_resource_monitor
// and ObjectNotifier constructor and destructor (src/resource.cc,
// src/heap.cc; run.sh monitor_notifier_oom extracts them as
// event-monitor-lifetime does). Either native allocation (the notifier, its
// message) may fail. An out-of-memory result (MALLOC_FAILED) leaves the
// state as it was:
//   - the resource has no notifier (it had none: the only path that
//     allocates), its state and group, the group's source and process and
//     the event source's mutex are unchanged;
//   - the caller's notifier list (its anchor) and mailbox are unchanged,
//     and so is a notifier it already had (another resource's: its list
//     links); the registration reaches the process only through these
//     (the ObjectNotifier constructor and destructor, send_notify_message);
//     the whole Process is not compared: ESBMC 8.6 reads an extern
//     Process's words inconsistently (verified/CXX-VERIFICATION-PILOT.md, T5);
//   - nothing is sent, the argument slots are preserved;
//   - no memory is kept (--memory-leak-check: the failed registration frees
//     the notifier it allocated).
// The resource's state is 0 (no event pending): only a successful
// registration reads it (event-monitor-lifetime covers the pending case).

#include "prelude.h"
#define private public
#define protected public
#include "process.cc"
#include "primitive_events.cc"
#undef protected
#undef private
#include "event_proxy.h"
#include "oom_clean.h"

using namespace toit;
extern EventSource source;
extern ResourceGroup group;
extern Resource watched;
extern Process receiver;
extern Mutex source_mutex;
extern VM vm;
extern Scheduler scheduler;
extern Object* arbitrary_reference();
VM* VM::current_ = &vm;
static unsigned allocations, fail_at, sends;
static bool source_held;
static ObjectNotifier* allocate_root(Process* process, Object* monitor) {
  if (++allocations == fail_at) return nullptr;
  void* storage = malloc(sizeof(ObjectNotifier));
  CXXV_ASSUME(storage != nullptr);
  return new (storage) ObjectNotifier(process, monitor);
}
static ObjectNotifyMessage* allocate_message(ObjectNotifier* notifier) {
  if (++allocations == fail_at) return nullptr;
  return new ObjectNotifyMessage(notifier);
}

// Spell out the destructor and storage release for the placement-constructed
// root (ESBMC 8.6 runs no destructor defined outside its class:
// verified/CXX-VERIFICATION-PILOT.md, T4).
static void destroy_root(ObjectNotifier* n) {
  n->~ObjectNotifier();
  free(n);
}

namespace toit {
#include "monitor_notifier_oom.inc"
}

void Locker::enter() {
  CXXV_ASSERT(mutex() == &source_mutex && !source_held, "serialize monitor registration");
  source_held = true;
}
void Locker::leave() {
  CXXV_ASSERT(mutex() == &source_mutex && source_held, "release the source mutex");
  source_held = false;
}

void Scheduler::send_notify_message(ObjectNotifier* n) {
  CXXV_ASSERT(this == &scheduler && source_held && n == watched.object_notifier(), "send only a published notifier");
  ++sends;
}

int main() {
  static_assert(WORD_BIT_SIZE == CXXV_WORD_BITS, "target word width");
  vm.scheduler_ = &scheduler;
  source.mutex_ = &source_mutex;
  group.event_source_ = &source;
  watched.resource_group_ = &group;
  watched.set_object_notifier(nullptr);
  watched.set_state(0);
  new (&receiver.messages_) MessageFIFO();
  auto& roots = receiver.object_heap()->object_notifiers_;
  new (&roots) ObjectNotifierList();
  // Optionally a notifier the process already has, for another resource.
  static uword other_storage[(sizeof(ObjectNotifier) + sizeof(uword) - 1) / sizeof(uword)];
  ObjectNotifier* other = nullptr;
  if (nondet_bool()) other = new (other_storage) ObjectNotifier(&receiver, arbitrary_reference());
  // 1 fails the notifier, 2 fails its message: the out-of-memory paths
  // (the successful registration is event-monitor-lifetime's).
  fail_at = nondet_uchar();
  CXXV_ASSUME(fail_at == 1 || fail_at == 2);
  cxxv::EventProxy group_proxy, resource_proxy;
  group_proxy.initialize(&group);
  resource_proxy.initialize(&watched);
  Object* monitor = arbitrary_reference();
  Object* frame[] = {resource_proxy.object, group_proxy.object, monitor};

  // The resource, the group and the event source are polymorphic objects,
  // compared by their fields (their words, vtable included, would be
  // compared by snapshots that ESBMC 8.6 reads inconsistently:
  // verified/CXX-VERIFICATION-PILOT.md, T5).
  cxxv::Snapshot<sizeof(roots)> notifiers_before(&roots);
  cxxv::Snapshot<sizeof(receiver.messages_)> mailbox_before(&receiver.messages_);
  cxxv::Snapshot<sizeof(other_storage)> other_before(other_storage);
  cxxv::Snapshot<sizeof(group_proxy.words)> group_proxy_before(group_proxy.words);
  cxxv::Snapshot<sizeof(resource_proxy.words)> resource_proxy_before(resource_proxy.words);
  Mutex* source_mutex_before = source.mutex_;
  Process* group_process_before = group.process();
  Object* result = primitive_register_monitor_notifier(&receiver, frame + 2);
  if (cxxv::is_oom_result(result)) {
    CXXV_OOM_CLEAN(watched.object_notifier() == nullptr && watched.state() == 0 && watched.resource_group() == &group,
                   "the resource has no notifier");
    CXXV_OOM_CLEAN(notifiers_before.same() && other_before.same() && mailbox_before.same(), "the caller's notifiers and mailbox are unchanged");
    CXXV_OOM_CLEAN(group.event_source() == &source && group.process() == group_process_before && source.mutex_ == source_mutex_before,
                   "the group and the event source are unchanged");
    CXXV_OOM_CLEAN(group_proxy_before.same() && resource_proxy_before.same(), "the argument proxies are unchanged");
    CXXV_OOM_CLEAN(sends == 0, "nothing is sent");
    CXXV_OOM_CLEAN(frame[0] == resource_proxy.object && frame[1] == group_proxy.object && frame[2] == monitor,
                   "the argument slots are unchanged");
  }
  CXXV_ASSERT(!source_held, "release the source mutex on every path");
  // A registered notifier is taken down again (no leak on that path).
  source.delete_resource_monitor(&watched);
  if (other != nullptr) other->unlink();
}
