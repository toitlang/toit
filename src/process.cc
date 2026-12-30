// Copyright (C) 2018 Toitware ApS.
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

#include "entropy_mixer.h"
#include "flags.h"
#include "heap.h"
#include "heap_report.h"
#include "interpreter.h"
#include "objects_inline.h"
#include "os.h"
#include "process.h"
#include "process_group.h"
#include "resource.h"
#include "scheduler.h"
#include "vm.h"

#ifdef TOIT_ESP32
#include <esp_heap_caps.h>
#include <sdkconfig.h>
#elif defined(TOIT_EC618)
extern "C" size_t xPortGetFreeHeapSize(void);
#ifndef CONFIG_TOIT_SANDBOX_HEAP_FLOOR_KB
#define CONFIG_TOIT_SANDBOX_HEAP_FLOOR_KB 16
#endif
#ifndef CONFIG_TOIT_SANDBOX_GROWTH_HEADROOM_KB
#define CONFIG_TOIT_SANDBOX_GROWTH_HEADROOM_KB 16
#endif
#ifndef CONFIG_TOIT_SANDBOX_START_KB
#define CONFIG_TOIT_SANDBOX_START_KB 16
#endif
#endif

namespace toit {

#ifndef TOIT_FREERTOS
// Host: the bytes the sandboxed processes hold in the simulated system heap
// (their heaps, as each last counted itself: Process::simulated_heap_bytes_).
static std::atomic<word> simulated_sandbox_bytes(0);
#endif

// The restart delays of sandboxed programs that keep dying of out-of-memory.
// Guarded by the process mutex (OS::process_mutex).
static SandboxRestartDamper sandbox_restart_damper;

// A message refused at the sandbox heap floor that hasn't yet led to a
// collection of every process, and the time of the last such collection
// (Process::take_floor_refusal).
static std::atomic<bool> floor_refused(false);
static std::atomic<int64> floor_collection_us(0);

const char* Process::StateName[] = {
  "IDLE",
  "SCHEDULED",
  "RUNNING",
};

static uword program_image_size(const Program* program) {
  return program ? program->size_no_assets() : 0;
}

Process::Process(Program* program, ProcessRunner* runner, ProcessGroup* group, SystemMessage* termination, InitialMemoryManager* initial_memory)
    : id_(VM::current()->scheduler()->next_process_id())
    , next_task_id_(0)
    , program_(program)
    , runner_(runner)
    , group_(group)
    , policy_(group->policy())
    , program_heap_size_(program_image_size(program))
    , entry_(Method::invalid())
    , spawn_method_(Method::invalid())
    , object_heap_(
        program,
        this,
        initial_memory ? initial_memory->initial_chunk : null,
        initial_memory ? initial_memory->global_variables : null,
        initial_memory ? initial_memory->heap_mutex : null)
    , last_bytes_allocated_(0)
    , termination_message_(termination)
    , random_seeded_(false)
    , random_state0_(1)
    , random_state1_(2)
    , signals_(0)
    , state_(IDLE)
    , scheduler_thread_(null) {
  if (initial_memory) initial_memory->dont_auto_free();
  // The heap cap of the policy is installed by the VM and can not be raised
  // by the program (see the set_max_heap_size primitive).
  word max_heap = policy_->quotas().max_heap_bytes;
  if (program && max_heap > 0) {
    object_heap_.set_max_heap_size(max_heap);
    object_heap_.update_pending_limit();
    // The ObjectHeap constructor computed the first limit before the cap
    // was known (two pages): the heap starts with the capped one.
    object_heap_.limit_ = object_heap_.pending_limit_;
  }
  // We can't start a process from a heap that has not been linearly allocated
  // because we use the address range to distinguish program pointers and
  // process pointers.
  ASSERT(!program || program_heap_size_ > 0);
  // Link this process to the program heap.
  group_->add(this);
#if defined(TOIT_WINDOWS)
  current_directory_ = null;
#else
  current_directory_ = -1;
#endif
  ASSERT(group_->lookup(id_) == this);

  if (program) {
    false_object_ = program->false_object();
    true_object_ = program->true_object();
    null_ = program->null_object();
#ifndef TOIT_FREERTOS
    // Host: the initial heap is in the simulated system heap from the
    // start. Before, a sandbox was counted only when its heap first grew or
    // was collected: one that did neither left the simulated heap 32 KB
    // freer than it was.
    count_simulated_heap();
#endif
  } else {
    false_object_ = null;
    true_object_ = null;
    null_ = null;
  }
}

Process::Process(Program* program, ProcessGroup* group, SystemMessage* termination, InitialMemoryManager* initial_memory)
    : Process(program, null, group, termination, initial_memory) {
  entry_ = program->entry_main();
}

Process::Process(Program* program, ProcessGroup* group, SystemMessage* termination, Method method, InitialMemoryManager* initial_memory)
    : Process(program, null, group, termination, initial_memory) {
  entry_ = program->entry_spawn();
  spawn_method_ = method;
}

Process::Process(ProcessRunner* runner, ProcessGroup* group, SystemMessage* termination)
    : Process(null, runner, group, termination, null) {}

Process::~Process() {
  state_ = TERMINATING;
#ifndef TOIT_FREERTOS
  simulated_sandbox_bytes -= simulated_heap_bytes_;
#endif
  MessageDecoder::deallocate(main_arguments_);
  MessageDecoder::deallocate(spawn_arguments_);
  delete termination_message_;

  // Clean up unclaimed resource groups.
  while (ResourceGroup* r = resource_groups_.first()) {
    r->tear_down();  // Also removes from linked list.
  }

#if defined(TOIT_WINDOWS)
  free(const_cast<void*>(void_cast(current_directory_)));
#else
  if (current_directory_ >= 0) {
    OS::close(current_directory_);
  }
#endif

  // Use [has_message] to ensure that system_acks are processed and message
  // budget is returned.
  while (has_messages()) {
    remove_first_message();
  }
  // Each share went with its group's last message (a share left behind
  // would leak).
  ASSERT(shares_ == null && restricted_count_ == 0 && restricted_bytes_ == 0);

  Locker locker(OS::tls_mutex());
  while (auto certificate = root_certificates_.remove_first()) {
    delete certificate;
  }
}

ExternalAdmission Process::adopt_external_allocations(const word* sizes, uword count) {
  if (object_heap_.has_max_heap_size()) {
    // The sum; a sum above a word (on 32 bits, MESSAGING_ENCODING_MAX_EXTERNALS
    // blocks below 2^30 each can exceed it) never fits.
    word total = 0;
    for (uword i = 0; i < count; i++) {
      word size = sizes[i];
      if (size < 0 || size > INTPTR_MAX - total) return EXTERNALS_NEVER_FIT;
      total += size;
    }
    if (total != 0) {
      // A heap always holds its first page (the new space's), so blocks
      // above the quota less a page fit after no collection.
      word max = object_heap_.max_heap_size();
      if (max <= TOIT_PAGE_SIZE || total > max - TOIT_PAGE_SIZE) return EXTERNALS_NEVER_FIT;
      if (!should_allow_external_allocation(total)) return EXTERNALS_NO_ROOM;
    }
  }
#if defined(TOIT_SANDBOX_RUST_GC_EXPERIMENT) && defined(TOIT_SANDBOX_RUST_GC_GEN)
  else {
    // EXPERIMENTAL (DEVICE-GEN.md stage 5, TOIT_SANDBOX_GC_YOUNG_EXT): a
    // heap without a quota whose young space is full collects first (the
    // message stays queued; the retry adopts the blocks).
    word total = 0;
    for (uword i = 0; i < count; i++) {
      if (sizes[i] > 0 && sizes[i] <= INTPTR_MAX - total) total += sizes[i];
    }
    if (object_heap_.rust_gen_external_refused(total)) return EXTERNALS_NO_ROOM;
  }
#endif
  for (uword i = 0; i < count; i++) register_external_allocation(sizes[i]);
  return EXTERNALS_ADOPTED;
}

void Process::set_main_arguments(uint8* arguments) {
  ASSERT(main_arguments_ == null);
  main_arguments_ = arguments;
}

void Process::set_spawn_arguments(uint8* arguments) {
  ASSERT(spawn_arguments_ == null);
  spawn_arguments_ = arguments;
}

#ifndef TOIT_EMBEDDED
void Process::set_main_arguments(char** argv) {
  ASSERT(main_arguments_ == null);
  int argc = 0;
  if (argv) {
    while (argv[argc] != null) argc++;
  }

  word size;
  { MessageEncoder encoder(null);
    encoder.encode_arguments(argv, argc);
    size = encoder.buffer_size();
  }

  uint8* buffer = unvoid_cast<uint8*>(malloc(size));  // Never fails on host.
  ASSERT(buffer != null)
  MessageEncoder encoder(null, buffer, size, 0);  // Takes over buffer.
  bool ok = encoder.encode_arguments(argv, argc);
  USE(ok);
  ASSERT(ok);
  main_arguments_ = encoder.take_buffer();
}

void Process::set_spawn_arguments(SnapshotBundle system, SnapshotBundle application) {
  ASSERT(spawn_arguments_ == null);
  word size;
  unsigned externals;
  { MessageEncoder encoder(null);
    encoder.encode_bundles(system, application);
    size = encoder.buffer_size();
    externals = encoder.externals_count();
  }

  uint8* buffer = unvoid_cast<uint8*>(malloc(size));  // Never fails on host.
  ASSERT(buffer != null)
  MessageEncoder encoder(null, buffer, size, externals);  // Takes over buffer.
  bool ok = encoder.encode_bundles(system, application);
  USE(ok);
  ASSERT(ok);
  spawn_arguments_ = encoder.take_buffer();
}
#endif

SystemMessage* Process::take_termination_message(uint8 result) {
#if defined(TOIT_ESP32) && CONFIG_TOIT_HEARTBEAT_S > 0
  // Diagnostic (with the heartbeat): every process end, so a container that
  // dies without a trace is seen.
  printf("[process %d (group %d) exited: %d]\n", id(), group_->id(), static_cast<int>(result));
#endif
  // A sandboxed run that dies after its group ran out of memory, or that was
  // ended because a reply to it was lost (which happens when memory is
  // short), delays the next sandboxed start of its program (called under
  // the scheduler lock, which guards the group's report limiter).
  if (result != 0 && program_ != null && policy_->is_untrusted() &&
      (result == SANDBOX_EXIT_REPLY_LOST || group_->out_of_memory_report_limiter()->has_reported())) {
    Locker locker(OS::process_mutex());
    sandbox_restart_damper.note_failed_run(program_->id(), OS::get_monotonic_time());
  }
  SystemMessage* message = termination_message_;
  termination_message_ = null;
  message->set_pid(id());

  // Encode the exit value as small integer in the termination message.
  MessageEncoder::encode_process_message(message->data(), result);

  return message;
}


String* Process::allocate_string(const char* content, word length) {
  String* result = allocate_string(length);
  if (result == null) return result;  // Allocation failure.
  // Initialize object.
  String::MutableBytes bytes(result);
  bytes._initialize(content);
  return result;
}

String* Process::allocate_string(word length) {
  // The external representation charges one more byte for its terminator.
  if (length < 0 || length == INTPTR_MAX) return null;
  bool can_fit_in_heap_block = length <= String::max_internal_size_in_process();
  if (can_fit_in_heap_block) {
    String* result = object_heap()->allocate_internal_string(length);
    if (result != null) return result;
#ifdef TOIT_GC_LOGGING
    printf("[gc @ %p%s | string allocation failed, length = %" PRIdPTR " (heap)]\n",
        this, VM::current()->scheduler()->is_boot_process(this) ? "*" : " ",
        length);
#endif
    return null;
  }

  AllocationManager allocation(this);
  uint8* memory;
  {
    HeapTagScope scope(ITERATE_CUSTOM_TAGS + EXTERNAL_STRING_MALLOC_TAG);
    memory = allocation.alloc(length + 1);
  }
  if (memory == null) {
#ifdef TOIT_GC_LOGGING
      printf("[gc @ %p%s | string allocation failed, length = %" PRIdPTR " (malloc)]\n",
          this, VM::current()->scheduler()->is_boot_process(this) ? "*" : " ",
          length);
#endif
    return null;
  }
  memset(memory, 0, length);
  memory[length] = '\0';  // External strings should be zero-terminated.
  String* result = object_heap()->allocate_external_string(length, memory, true);
  if (result != null) {
    allocation.keep_result();
    return result;
  }
#ifdef TOIT_GC_LOGGING
    printf("[gc @ %p%s | string allocation failed, length = %" PRIdPTR " (after malloc)]\n",
        this, VM::current()->scheduler()->is_boot_process(this) ? "*" : " ",
        length);
#endif
    return null;
}

Object* Process::allocate_string_or_error(const char* content) {
  return allocate_string_or_error(content, strlen(content));
}

Object* Process::allocate_string_or_error(const char* content, word length) {
  String* result = allocate_string(content, length);
  if (result == null) return Error::from(program()->allocation_failed());
  return result;
}

String* Process::allocate_string(const char* content) {
  return allocate_string(content, strlen(content));
}

word Process::sandbox_heap_floor() {
  // Without sandboxes there is no floor: the checks behind it fold away.
  if (!SANDBOX_SUPPORTED) return 0;
#if defined(TOIT_ESP32) || defined(TOIT_EC618)
  return static_cast<word>(CONFIG_TOIT_SANDBOX_HEAP_FLOOR_KB) * KB;
#elif defined(TOIT_EMBEDDED)
  return 0;
#else
  return Flags::sandbox_heap_floor > 0 ? Flags::sandbox_heap_floor : 0;
#endif
}

word Process::sandbox_growth_headroom() {
#if defined(TOIT_ESP32) || defined(TOIT_EC618)
  return static_cast<word>(CONFIG_TOIT_SANDBOX_GROWTH_HEADROOM_KB) * KB;
#elif defined(TOIT_EMBEDDED)
  return 0;
#else
  return Flags::sandbox_growth_headroom > 0 ? Flags::sandbox_growth_headroom : 0;
#endif
}

word Process::sandbox_start_bytes() {
#if defined(TOIT_ESP32) || defined(TOIT_EC618)
  return static_cast<word>(CONFIG_TOIT_SANDBOX_START_KB) * KB;
#elif defined(TOIT_EMBEDDED)
  return 0;
#else
  return Flags::sandbox_start_bytes > 0 ? Flags::sandbox_start_bytes : 0;
#endif
}

word Process::system_free_bytes() {
#if defined(TOIT_ESP32)
  // The memory the system process and the install-time verifier allocate
  // from (heap pages, malloc).
  return static_cast<word>(heap_caps_get_free_size(MALLOC_CAP_8BIT));
#elif defined(TOIT_EC618)
  // The cmpctmalloc heap (toolchains/ec618/project/src/heap_7.c) that
  // malloc and so the heap pages (OS::allocate_pages) come from.
  return static_cast<word>(xPortGetFreeHeapSize());
#elif defined(TOIT_FREERTOS)
  return 0;
#else
  // Host: a simulated system heap of -Xsandbox_system_heap bytes that holds
  // the heaps of the sandboxed processes (for tests).
  word system = Flags::sandbox_system_heap;
  word used = simulated_sandbox_bytes.load();
  return used >= system ? 0 : system - used;
#endif
}

word Process::sandbox_heap_room() {
  const word floor = sandbox_heap_floor();
  if (floor <= 0 || !policy_->is_untrusted()) return -1;
#ifndef TOIT_FREERTOS
  // Count this process's heap as it is now (the others as they last
  // counted themselves).
  count_simulated_heap();
#endif
  // Growth stops at the floor plus the headroom (see process.h).
  const word mark = floor + sandbox_growth_headroom();
  word free = system_free_bytes();
  return free > mark ? free - mark : 0;
}

#ifndef TOIT_FREERTOS
void Process::count_simulated_heap() {
  // Only sandboxed heaps, and only while the system heap is simulated.
  if (Flags::sandbox_system_heap <= 0 || !policy_->is_untrusted()) return;
  word reserved = static_cast<word>(Utils::min(object_heap_.reserved_heap_bytes(), static_cast<uword>(INTPTR_MAX / 4)));
  simulated_sandbox_bytes += reserved - simulated_heap_bytes_;
  simulated_heap_bytes_ = reserved;
}
#endif

Process::SandboxStart Process::sandbox_start_check(const uint8* program_id, bool report_short_of_memory) {
  const word floor = sandbox_heap_floor();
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
  }
  SandboxStart verdict = SANDBOX_START_ALLOWED;
  if (delay_us > 0) {
    verdict = SANDBOX_START_DELAYED;
  } else if (free < mark || free - mark < start) {
    verdict = SANDBOX_START_SHORT_OF_MEMORY;
  }
  if (verdict == SANDBOX_START_ALLOWED) return verdict;
  if (verdict == SANDBOX_START_SHORT_OF_MEMORY && !report_short_of_memory) return verdict;
#ifdef TOIT_EMBEDDED
  FILE* out = stdout;
#else
  FILE* out = stderr;
#endif
  if (verdict == SANDBOX_START_DELAYED) {
    fprintf(out, "[sandbox start refused: its last run ran out of memory, next start in %d ms]\n",
            static_cast<int>(delay_us / 1000));
  } else {
    fprintf(out, "[sandbox start refused: %d KB free, the floor, the growth headroom and a start need %d KB]\n",
            static_cast<int>(free / KB), static_cast<int>((static_cast<int64>(mark) + start) / KB));
  }
  return verdict;
}

ByteArray* Process::allocate_byte_array(word length, bool force_external) {
  if (length < 0) return null;
  if (force_external || length > ByteArray::max_internal_size_in_process()) {
    // Byte array cannot fit within a heap block so place content in malloced space.
    AllocationManager allocation(this);
    uint8* memory;
    {
      HeapTagScope scope(ITERATE_CUSTOM_TAGS + EXTERNAL_BYTE_ARRAY_MALLOC_TAG);
      memory = allocation.alloc(length);
    }
    if (memory == null) {
      // Malloc failed, report it.
#ifdef TOIT_GC_LOGGING
      printf("[gc @ %p%s | byte array allocation failed, length = %" PRIdPTR " (malloc)]\n",
          this, VM::current()->scheduler()->is_boot_process(this) ? "*" : " ",
          length);
#endif
      return null;
    }
    if (ByteArray* result = object_heap()->allocate_external_byte_array(length, memory, true)) {
      allocation.keep_result();
      return result;
    }
#ifdef TOIT_GC_LOGGING
    printf("[gc @ %p%s | byte array allocation failed, length = %" PRIdPTR " (after malloc)]\n",
        this, VM::current()->scheduler()->is_boot_process(this) ? "*" : " ",
        length);
#endif
    return null;
  }
  if (ByteArray* result = object_heap()->allocate_internal_byte_array(length)) return result;
#ifdef TOIT_GC_LOGGING
  printf("[gc @ %p%s | byte array allocation failed, length = %" PRIdPTR " (heap)]\n",
      this, VM::current()->scheduler()->is_boot_process(this) ? "*" : " ",
      length);
#endif
  return null;
}

// The counter must remain representable even for an unlimited mailbox. A
// scaled quota above INTPTR_MAX admits every representable total.
static bool mailbox_has_room(word used, word added, word quota, word factor) {
  ASSERT(factor > 0);
  if (used < 0 || added < 0 || added > INTPTR_MAX - used) return false;
  return quota <= 0 || quota > INTPTR_MAX / factor || used + added <= quota * factor;
}

bool Process::_append_message(Message* message) {
  Locker locker(OS::process_mutex());
  if (message->is_object_notify()) {
    ObjectNotifyMessage* obj_notify = static_cast<ObjectNotifyMessage*>(message);
    if (obj_notify->is_queued()) return true;
    obj_notify->mark_queued();
  } else if (message->is_system()) {
    return append_system_message_locked(static_cast<SystemMessage*>(message), -1);
  }
  messages_.append(message);
  return true;
}

bool Process::_append_message(SystemMessage* system, int reply_to) {
  Locker locker(OS::process_mutex());
  return append_system_message_locked(system, reply_to);
}

// The quota of a messaging-restricted sender's share of one mailbox: the
// sender's own quota, and at most the receiver's quota when it has one, so
// that one sender group takes at most a RECEIVER_FACTOR-th of a bounded
// mailbox.
static word share_quota(word sender_quota, word receiver_quota) {
  if (receiver_quota > 0 && (sender_quota <= 0 || receiver_quota < sender_quota)) return receiver_quota;
  return sender_quota;
}

SenderShare** Process::find_share_locked(int gid) {
  SenderShare** link = &shares_;
  while (*link != null && (*link)->gid != gid) link = &(*link)->next;
  return link;
}

bool Process::append_system_message_locked(SystemMessage* system, int reply_to) {
  word size = system->size();
  // Quotas of the receiver. They bound the whole mailbox, including the
  // messages from trusted senders (for example RPC replies), so they are
  // a multiple of the per-sender quotas below: a sandboxed process that
  // fills its mailbox with its own messages still gets its replies.
  const PolicyQuotas& quotas = policy_->quotas();
  const word factor = PolicyQuotas::RECEIVER_FACTOR;
  bool room = mailbox_has_room(mailbox_count_, 1, quotas.max_mailbox_messages, factor) &&
      mailbox_has_room(mailbox_bytes_, size, quotas.max_mailbox_bytes, factor);
  // Quotas of a messaging-restricted sender, on its group's share of this
  // mailbox. They protect every receiver, including the system process,
  // from being flooded by sandboxed code. A share is per sender group and
  // receiver: a sender can't take another sender's share of a mailbox, and
  // a receiver that doesn't process its messages holds only the shares in
  // its own mailbox, not what the senders may queue elsewhere.
  SenderShare** link = null;
  if (room && system->is_restricted()) {
    link = find_share_locked(system->gid());
    word used_count = *link == null ? 0 : (*link)->count;
    word used_bytes = *link == null ? 0 : (*link)->bytes;
    room = mailbox_has_room(used_count, 1, share_quota(system->restricted_max_count(), quotas.max_mailbox_messages), 1) &&
        mailbox_has_room(used_bytes, size, share_quota(system->restricted_max_bytes(), quotas.max_mailbox_bytes), 1);
    // All sandboxed senders together, at a receiver with quotas: at most
    // (RECEIVER_FACTOR - 1) times them, the rest stays for trusted senders
    // (RPC replies to this receiver among them). At a receiver without
    // quotas (the system process) there is no such bound: it would let
    // one sandbox lock the others out; the floor bounds the device.
    room = room && mailbox_has_room(restricted_count_, 1, quotas.max_mailbox_messages, factor - 1) &&
        mailbox_has_room(restricted_bytes_, size, quotas.max_mailbox_bytes, factor - 1);
  }
  // The sandbox heap floor: the memory of a message to or from a sandbox.
  if (room) room = message_floor_allows_locked(system, size);
  if (!room) {
    // A refused reply would leave the sandboxed caller waiting: it gets an
    // error reply instead, if there is room for one.
    if (reply_to < 0) queue_reply_notice_locked(system);
    return false;
  }
  // The first message of a sender group here gets a new share. Without
  // the memory for it the message is refused like one over the quota.
  SenderShare* added = null;
  if (link != null && *link == null) {
    added = _new SenderShare();
    if (added == null) return false;
    added->next = null;
    added->gid = system->gid();
    added->count = 0;
    added->bytes = 0;
  }
  // A grant belongs to a delivered request. Linking a message into the
  // FIFO and charging the admitted counters cannot fail after this point.
  if (reply_to >= 0 && !group_->grant_send_to(reply_to)) {
    delete added;
    return false;
  }
  if (link != null) {
    if (added != null) *link = added;
    SenderShare* share = *link;
    share->count++;
    share->bytes += size;
    restricted_count_++;
    restricted_bytes_ += size;
  }
  mailbox_count_++;
  mailbox_bytes_ += size;
  charge_simulated_message_locked(system, size);
  messages_.append(system);
  return true;
}

bool Process::is_floor_charged(SystemMessage* system) const {
  return policy_->is_untrusted() || system->is_restricted();
}

bool Process::message_floor_allows_locked(SystemMessage* system, word size) {
  if (!is_floor_charged(system)) return true;
  const word floor = sandbox_heap_floor();
  if (floor <= 0) return true;
  // A sandboxed receiver with an empty mailbox takes a message from a
  // trusted sender anyway: it runs then, and gets the error replies of the
  // replies it was refused (queue_reply_notice_locked). Messaging-restricted
  // senders get the refusal.
  if (!system->is_restricted() && mailbox_count_ == 0) return true;
#ifdef TOIT_FREERTOS
  // The message is allocated: what is free is what is left.
  bool allowed = system_free_bytes() >= floor;
#else
  word free = system_free_bytes();
  bool allowed = free >= floor && free - floor >= size;
#endif
  // The next collection collects every process (take_floor_refusal).
  if (!allowed) floor_refused.store(true, std::memory_order_relaxed);
  return allowed;
}

bool Process::take_floor_refusal() {
  if (!floor_refused.load(std::memory_order_relaxed)) return false;
  int64 now = OS::get_monotonic_time();
  int64 last = floor_collection_us.load(std::memory_order_relaxed);
  if (last != 0 && now - last < FLOOR_COLLECTION_INTERVAL_US) return false;
  // One caller wins; the others collect as they would have.
  if (!floor_collection_us.compare_exchange_strong(last, now, std::memory_order_relaxed)) return false;
  floor_refused.store(false, std::memory_order_relaxed);
  return true;
}

void Process::charge_simulated_message_locked(SystemMessage* system, word size) {
#ifndef TOIT_FREERTOS
  // Only while the system heap is simulated (-Xsandbox_system_heap).
  if (Flags::sandbox_system_heap > 0 && is_floor_charged(system)) simulated_sandbox_bytes += size;
#endif
}

void Process::uncharge_simulated_message_locked(SystemMessage* system, word size) {
#ifndef TOIT_FREERTOS
  if (Flags::sandbox_system_heap > 0 && is_floor_charged(system)) simulated_sandbox_bytes -= size;
#endif
}

void Process::queue_reply_notice_locked(SystemMessage* refused) {
  // Only RPC replies from unrestricted senders to a sandbox: restricted
  // senders learn of the refusal (QUOTA_EXCEEDED) and handle it.
  if (!policy_->is_untrusted() || refused->is_restricted() ||
      refused->type() != SYSTEM_RPC_REPLY || refused->data() == null) {
    return;
  }
  int id;
  if (!MessageDecoder::decode_rpc_reply_id(refused->data(), &id)) return;
  // A reply that gets neither delivered nor replaced by an error reply
  // would leave its call waiting forever (a sandbox waited 98 minutes in a
  // device run): the sandbox is ended instead (lose_reply_locked).
  // The error replies may exceed the mailbox quotas and the floor by a
  // small, fixed amount: REPLY_NOTICE_ALLOWANCE replies beyond the quotas,
  // REPLY_NOTICE_FLOOR_RESERVE bytes below the floor (for all sandboxes).
  const PolicyQuotas& quotas = policy_->quotas();
  const word factor = PolicyQuotas::RECEIVER_FACTOR;
  const word max_size = MessageEncoder::RPC_ERROR_REPLY_MAX_SIZE;
  // The counters must stay representable, also with unlimited quotas (0).
  if (!mailbox_has_room(mailbox_count_, 1, 0, 1) || !mailbox_has_room(mailbox_bytes_, max_size, 0, 1)) {
    lose_reply_locked(id);
    return;
  }
  word count_quota = quotas.max_mailbox_messages;
  word bytes_quota = quotas.max_mailbox_bytes;
  if (count_quota > 0 && count_quota <= (INTPTR_MAX - REPLY_NOTICE_ALLOWANCE) / factor &&
      mailbox_count_ >= count_quota * factor + REPLY_NOTICE_ALLOWANCE) {
    lose_reply_locked(id);
    return;
  }
  if (bytes_quota > 0 && bytes_quota <= (INTPTR_MAX - REPLY_NOTICE_ALLOWANCE * max_size) / factor &&
      mailbox_bytes_ > bytes_quota * factor + (REPLY_NOTICE_ALLOWANCE - 1) * max_size) {
    lose_reply_locked(id);
    return;
  }
  const word floor = sandbox_heap_floor();
  if (floor > 0 && system_free_bytes() < floor - REPLY_NOTICE_FLOOR_RESERVE + max_size) {
    lose_reply_locked(id);
    return;
  }
  word size = 0;
  uint8* data = MessageEncoder::encode_rpc_error_reply(id, "QUOTA_EXCEEDED", &size);
  if (data == null) {
    lose_reply_locked(id);
    return;
  }
  SystemMessage* notice = _new SystemMessage(SYSTEM_RPC_REPLY, refused->gid(), refused->pid(), data);
  if (notice == null) {
    free(data);
    lose_reply_locked(id);
    return;
  }
  notice->set_size(size);
  mailbox_count_++;
  mailbox_bytes_ += size;
  charge_simulated_message_locked(notice, size);
  messages_.append(notice);
}

void Process::lose_reply_locked(int id) {
  if (signals() & KILL) return;
#ifdef TOIT_EMBEDDED
  printf(
#else
  fprintf(stderr,
#endif
         "[sandbox %d (group %d) ended: the reply to its call %d could not be delivered]\n",
         this->id(), group_->id(), id);
  kill_for_policy(SANDBOX_EXIT_REPLY_LOST);
}

bool Process::has_messages() {
  Locker locker(OS::process_mutex());
  return !messages_.is_empty();
}

Message* Process::peek_message() {
  Locker locker(OS::process_mutex());
  return messages_.first();
}

void Process::remove_first_message() {
  Locker locker(OS::process_mutex());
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
  delete message;
}

int Process::message_count() {
  Locker locker(OS::process_mutex());
  int count = 0;
  for (MessageFIFO::Iterator it = messages_.begin(); it != messages_.end(); ++it) {
    count++;
  }
  return count;
}

void Process::publish_heap_stats() {
  heap_stats_requested_ = false;
  // An external process (a ProcessRunner) has no Toit heap.
  if (program_ == null) return;
  heap_stats_.bytes_allocated = object_heap_.bytes_allocated();
  heap_stats_.bytes_reserved = object_heap_.bytes_reserved();
  heap_stats_.total_bytes_allocated = object_heap_.total_bytes_allocated();
  heap_stats_.gc_count = object_heap_.gc_count(NEW_SPACE_GC);
  heap_stats_.full_gc_count = object_heap_.gc_count(FULL_GC);
  heap_stats_.full_compacting_gc_count = object_heap_.gc_count(COMPACTING_GC);
}

#ifdef TOIT_EC618
extern "C" int32_t rngGenRandom(uint8_t rand[24]);
#endif

void Process::_ensure_random_seeded() {
  if (random_seeded_) return;
  uint8 seed[16];
#ifdef TOIT_EC618
  // On EC618, the EntropyMixer static instance may not be safely initialized
  // (its constructor needs FreeRTOS which may not be up during static init).
  // Seed directly from the hardware RNG.
  uint8_t rand_buf[24];
  if (rngGenRandom(rand_buf) == 0) {
    memcpy(seed, rand_buf, sizeof(seed));
  } else {
    // Fallback: constant seed. Not ideal but prevents a crash.
    memset(seed, 0x42, sizeof(seed));
  }
#else
#if defined(TOIT_ZEPHYR)
  // Fail closed when the hardware entropy source is unavailable.
  if (!EntropyMixer::instance()->get_entropy(seed, sizeof(seed))) {
    FATAL("hardware entropy source unavailable");
  }
#else
  if (!EntropyMixer::instance()->get_entropy(seed, sizeof(seed))) {
    memset(seed, 0x42, sizeof(seed));
  }
#endif
#endif
  random_seed(seed, sizeof(seed));
  random_seeded_ = true;
}

uint64 Process::random() {
  _ensure_random_seeded();
  // xorshift128+.
  uint64 s1 = random_state0_;
  uint64 s0 = random_state1_;
  random_state0_ = s0;
  s1 ^= s1 << 23;
  s1 ^= s1 >> 18;
  s1 ^= s0;
  s1 ^= s0 >> 5;
  random_state1_ = s1;
  return random_state0_ + random_state1_;
}

void Process::random_seed(const uint8* buffer, size_t size) {
  random_state0_ = 0xdefa17;
  random_state1_ = 0xf00baa;
  memcpy(&random_state0_, buffer, Utils::min(size, sizeof(random_state0_)));
  if (size >= sizeof(random_state0_)) {
    buffer += sizeof(random_state0_);
    size -= sizeof(random_state0_);
    memcpy(&random_state1_, buffer, Utils::min(size, sizeof(random_state1_)));
  }
  random_seeded_ = true;
}

void Process::add_resource_group(ResourceGroup* r) {
  resource_groups_.prepend(r);
}

bool Process::may_add_permanent_resource_group() {
  if (!policy()->restricts_messaging()) return true;
  int count = 0;
  for (auto it : resource_groups_) {
    USE(it);
    if (++count >= MAX_RESTRICTED_RESOURCE_GROUPS) return false;
  }
  return true;
}

void Process::remove_resource_group(ResourceGroup* group) {
  ResourceGroup* g = resource_groups_.remove(group);
  ASSERT(g == group);
}

void Process::signal(Signal signal) {
  signals_ |= signal;
  SchedulerThread* s = scheduler_thread_;
  if (s != null) s->interpreter()->preempt();
}

void Process::clear_signal(Signal signal) {
  signals_ &= ~signal;
}

uint8 Process::update_priority() {
  uint8 priority = target_priority_;
  priority_ = priority;
  return priority;
}

#if defined(TOIT_WINDOWS)

const wchar_t* Process::current_directory() { return current_directory_; }
void Process::set_current_directory(const wchar_t* current_directory) {
  free(const_cast<void*>(void_cast(current_directory_)));
  current_directory_ = current_directory;
}

String* Process::allocate_string(const wchar_t* content) {
  word utf_16_length = wcslen(content);
  return allocate_string(content, utf_16_length);
}

String* Process::allocate_string(const wchar_t* content, word utf_16_length) {
  word length = Utils::utf_16_to_8(reinterpret_cast<const uint16*>(content), utf_16_length, null, 0);

  String* result = allocate_string(length);
  if (result == null) return null;

  String::MutableBytes bytes(result);

  Utils::utf_16_to_8(reinterpret_cast<const uint16*>(content), utf_16_length, bytes.address(), bytes.length());

  return result;
}

#endif

bool Process::already_has_root_certificate(const uint8* data, size_t length, const Locker& locker) {
  for (auto root : root_certificates_) {
    if (root->matches(data, length)) return true;
  }
  return false;
}

UnparsedRootCertificate::UnparsedRootCertificate(const uint8* data, size_t length, bool needs_delete)
    : data_(data), length_(length), needs_delete_(needs_delete) {}

UnparsedRootCertificate::~UnparsedRootCertificate() {
  if (needs_delete_) delete(data_);
  data_ = null;
}

bool UnparsedRootCertificate::matches(const uint8* data, size_t length) const {
  if (length != length_) return false;
  return memcmp(data, data_, length) == 0;
}

}
