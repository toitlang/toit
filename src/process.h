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

#pragma once

#include <atomic>

#include "heap.h"
#include "interpreter.h"
#include "linked.h"
#include "messaging.h"
#include "primitive_policy.h"
#include "profiler.h"
#include "resource.h"
#include "snapshot_bundle.h"

namespace toit {

class UnparsedRootCertificate;
typedef LinkedFifo<UnparsedRootCertificate> UnparsedRootCertificateList;

class UnparsedRootCertificate: public UnparsedRootCertificateList::Element {
 public:
  UnparsedRootCertificate(const uint8* data, size_t length, bool needs_delete);
  ~UnparsedRootCertificate();
  bool matches(const uint8* data, size_t length) const;

  const uint8* data() const { return data_; }
  size_t length() const { return length_; }

  void set_subject_hash(uint32 hash) { subject_hash_ = hash; }
  uint32 subject_hash() const { return subject_hash_; }

 private:
  const uint8* data_;
  size_t length_;
  uint32 subject_hash_ = 0;
  bool needs_delete_;
};

// Process is linked into two different linked lists, so we have to make
// use of the arbitrary N template argument to distinguish the two.
typedef LinkedList<Process, 1> ProcessListFromProcessGroup;
typedef LinkedFifo<Process, 2> ProcessListFromScheduler;

// The exit value of a sandboxed process whose RPC reply could be neither
// delivered nor replaced by an error reply (Process::lose_reply_locked).
// Next to the policy exit values of primitive_policy.h (241-243; that file
// is an input of the verification epoch). Keep in sync with
// lib/system/containers.toit.
static const int SANDBOX_EXIT_REPLY_LOST = 244;

// The messages one messaging-restricted sender group has queued in one
// mailbox: its share of that mailbox. A mailbox has a share for each such
// group with messages in it (Process::shares_), created with the group's
// first queued message and freed with its last, under the process mutex.
struct SenderShare {
  SenderShare* next;
  int gid;
  word count;
  word bytes;
};

class Process : public ProcessListFromProcessGroup::Element,
                public ProcessListFromScheduler::Element {
 public:
  enum Signal {
    KILL              = 1 << 0,
    PREEMPT           = 1 << 1,
  };

  enum State {
    IDLE,
    SCHEDULED,
    RUNNING,
    TERMINATING,

    SUSPENDED_IDLE,
    SUSPENDED_SCHEDULED,
    SUSPENDED_AWAITING_GC
  };

  // Should match the constants in lib/core/process.toit.
  static const uint8 PRIORITY_IDLE     = 0;
  static const uint8 PRIORITY_LOW      = 43;
  static const uint8 PRIORITY_NORMAL   = 128;
  static const uint8 PRIORITY_HIGH     = 213;
  static const uint8 PRIORITY_CRITICAL = 255;

  static const char* StateName[];

  // Constructor for an internal process based on Toit code.
  Process(Program* program, ProcessGroup* group, SystemMessage* termination, InitialMemoryManager* initial_memory);

  // Constructor for an internal process spawned from Toit code.
  Process(Program* program, ProcessGroup* group, SystemMessage* termination, Method method, InitialMemoryManager* initial_memory);

  // Constructor for an external process with no Toit code.
  Process(ProcessRunner* runner, ProcessGroup* group, SystemMessage* termination);

  // Construction support.
  void set_main_arguments(uint8* arguments);
  void set_spawn_arguments(uint8* arguments);
#ifndef TOIT_EMBEDDED
  void set_main_arguments(char** argv);
  void set_spawn_arguments(SnapshotBundle system, SnapshotBundle application);
#endif

  ~Process();

  int id() const { return id_; }
  bool has_task_id() const {
    return next_task_id_ <= INT32_MAX && Smi::is_valid(static_cast<int64>(next_task_id_));
  }
  int next_task_id() {
    ASSERT(has_task_id());
    return static_cast<int>(next_task_id_++);
  }

  bool is_suspended() const { return state_ == SUSPENDED_IDLE || state_ == SUSPENDED_SCHEDULED; }

  // The policy of the process. It is the policy of its process group and is
  // cached here for fast access from the interpreter and primitives.
  const PrimitivePolicy* policy() const { return policy_; }

  // Returns whether this process is privileged (runs with the system policy).
  bool is_privileged() const { return policy_->is_system(); }

  // Garbage collection operation for runtime objects.
  GcType gc(bool try_hard) {
    ASSERT(program() != null);  // Should not call GC on external processes.
    GcType type = object_heap()->gc(try_hard);
#ifndef TOIT_FREERTOS
    // Host: a collection may give heap pages back.
    count_simulated_heap();
#endif
    return type;
  }

  bool idle_since_gc() const { return idle_since_gc_; }
  void set_idle_since_gc(bool value) { idle_since_gc_ = value; }

  Program* program() { return program_; }
  ProcessGroup* group() { return group_; }
  ObjectHeap* object_heap() { return &object_heap_; }
  Task* task() { return object_heap()->task(); }

  ProcessRunner* runner() const { return runner_; }

  Method entry() const { return entry_; }
  uint8* main_arguments() { return main_arguments_; }
  void clear_main_arguments() { main_arguments_ = null; }

  Method spawn_method() const { return spawn_method_; }
  uint8* spawn_arguments() const { return spawn_arguments_; }
  void clear_spawn_arguments() { spawn_arguments_ = null; }

  // Handling of messages and completions.
  bool has_messages();
  Message* peek_message();
  void remove_first_message();
  int message_count();

  // The heap statistics of this process that Scheduler::process_stats
  // reports to other processes (system.process-stats), guarded by the
  // scheduler lock. The heap of a process changes without that lock, on the
  // thread that runs the process (allocation, its own collections) and on a
  // collector that has suspended it; a scavenge empties the new space's
  // chunk list for a moment. So the heap of another process is read only
  // while no thread runs or collects it (publish_heap_stats). While it does,
  // process_stats reports the numbers published before and asks for new
  // ones: the process publishes them the next time it stops running
  // (run_process), so that a process that is never idle when asked doesn't
  // report old numbers forever. Publishing reads the heap (walks the chunk
  // lists), so it is done only when asked.
  struct HeapStats {
    int64 bytes_allocated = 0;
    int64 bytes_reserved = 0;
    int64 total_bytes_allocated = 0;
    int gc_count = 0;
    int full_gc_count = 0;
    int full_compacting_gc_count = 0;
  };
  // Reads the heap. Called under the scheduler lock by the thread that runs
  // the process, or while the process is idle or scheduled.
  void publish_heap_stats();
  const HeapStats& heap_stats() const { return heap_stats_; }
  void request_heap_stats() { heap_stats_requested_ = true; }
  bool heap_stats_requested() const { return heap_stats_requested_; }

  SystemMessage* take_termination_message(uint8 result);

  uint64 random();
  void random_seed(const uint8* buffer, size_t size);

  State state() { return state_; }
  void set_state(State state) { state_ = state; }

  void add_resource_group(ResourceGroup* r);
  void remove_resource_group(ResourceGroup* r);

  // Whether the process may create another resource group with a primitive
  // that has no way to free it before the process exits. Bounded for
  // processes with restricted messaging (untrusted containers).
  bool may_add_permanent_resource_group();
  static const int MAX_RESTRICTED_RESOURCE_GROUPS = 64;

  SchedulerThread* scheduler_thread() { return scheduler_thread_; }
  void set_scheduler_thread(SchedulerThread* scheduler_thread) {
    scheduler_thread_ = scheduler_thread;
  }

  void signal(Signal signal);
  void clear_signal(Signal signal);
  uint32 signals() const { return signals_; }

  // Kills the process because it violated its policy. The [exit_value] is
  // reported in the termination message. Must be called with the scheduler
  // lock held.
  void kill_for_policy(uint8 exit_value) {
    if (kill_exit_value_ == 0) kill_exit_value_ = exit_value;
    signal(KILL);
  }
  uint8 kill_exit_value() const { return kill_exit_value_; }

  // Accounting of the CPU time used by the process (excluding the current
  // run). Only updated by the scheduler.
  int64 cpu_time_us() const { return cpu_time_us_; }
  void add_cpu_time_us(int64 us) { cpu_time_us_ += us; }

  // Timer accounting for the timer quota of the policy.
  bool try_add_timer() {
    word max = policy_->quotas().max_timers;
    if (max > 0 && timer_count_ >= max) return false;
    timer_count_++;
    return true;
  }
  void remove_timer() {
    if (timer_count_ > 0) timer_count_--;
  }

  // Processes have a priority in the range [0..255]. The scheduler
  // prioritizes running processes with higher priorities, so processes
  // with lower priorities might get starved by more important things.
  uint8 priority() const { return priority_; }

  // The scheduler needs to be in charge of updating priorities,
  // because it might have a process in queue determined by the
  // current priority and it needs to be able to find it there
  // again. Once a process is ready to run, the scheduler will
  // update the priority and make the target priority the current
  // priority.
  void set_target_priority(uint8 value) { target_priority_ = value; }
  uint8 update_priority();

  // TODO(mikkel): current_directory could be a union with an int and a char*. The clients of this member would know
  //               which field to access.
#if defined(TOIT_WINDOWS)
  const wchar_t* current_directory();
  void set_current_directory(const wchar_t* current_directory);
#else
  int current_directory() { return current_directory_; }
  void set_current_directory(int fd) { current_directory_ = fd; }
#endif
  int gc_count(GcType type) { return object_heap_.gc_count(type); }

  String* allocate_string(const char* content);
  String* allocate_string(word length);
  String* allocate_string(const char* content, word length);
  Object* allocate_string_or_error(const char* content);
  Object* allocate_string_or_error(const char* content, word length);
#if defined(TOIT_WINDOWS)
  String* allocate_string(const wchar_t* content);
  String* allocate_string(const wchar_t* content, word length);
#endif
  ByteArray* allocate_byte_array(word length, bool force_external=false);

  void set_max_heap_size(word bytes) {
    object_heap_.set_max_heap_size(bytes);
  }

  // The sandbox limits are levels of the free system heap, ordered so that
  // the heap growth of sandboxes can't push the system into the range where
  // their own messages are refused, and a sandbox doesn't start where it
  // couldn't grow (docs/sandbox-policy.md, "Quotas"), from the top:
  //   floor + growth headroom + start: a sandboxed container may start, after
  //       a collection of every process (sandbox_start_check);
  //   floor + growth headroom: sandboxed heaps stop growing (heap pages and
  //       external allocations: sandbox_heap_room);
  //   floor: messages to and from sandboxes are refused below it
  //       (message_floor_allows_locked); nothing sandboxed takes the floor.
  // Before, the heap growth stopped at the floor itself, so a sandbox that
  // had grown could no longer send, and no other sandbox could start.

  // The bytes the heap of this process may still take from the system heap
  // before only the floor and the growth headroom are left free, or -1 if no
  // floor applies (to trusted processes, or without a floor). The floor keeps
  // memory free for the system process and the trusted containers (the
  // install-time verifier runs in the system process): sandboxed heaps
  // (their pages and external allocations) don't grow into it, nor into the
  // headroom above it, which is kept for the messages of sandboxes.
  word sandbox_heap_room();

  // The sandbox heap floor in bytes (CONFIG_TOIT_SANDBOX_HEAP_FLOOR_KB, host
  // -Xsandbox_heap_floor), 0 if there is none.
  static word sandbox_heap_floor();

  // The free bytes above the floor that the heap growth of sandboxes leaves
  // (CONFIG_TOIT_SANDBOX_GROWTH_HEADROOM_KB, host
  // -Xsandbox_growth_headroom).
  static word sandbox_growth_headroom();

  // The free bytes above the growth mark (the floor and the growth headroom)
  // that starting a sandboxed container needs
  // (its first heap pages, method table and bookkeeping:
  // CONFIG_TOIT_SANDBOX_START_KB, host -Xsandbox_start_bytes).
  static word sandbox_start_bytes();

  // The free bytes of the system heap (host: of the simulated system heap,
  // -Xsandbox_system_heap, which holds the heaps of the sandboxed processes).
  static word system_free_bytes();

  enum SandboxStart {
    SANDBOX_START_ALLOWED,
    // The system heap has less free than the growth mark plus a start.
    SANDBOX_START_SHORT_OF_MEMORY,
    // The program waits for its restart delay.
    SANDBOX_START_DELAYED,
  };

  // Whether a sandboxed process of the program [program_id] (its uuid) may
  // be started now. Without a floor, always. With one, the system heap must
  // keep the growth mark (floor + growth headroom) free after what a
  // sandboxed process needs to start
  // (sandbox_start_bytes), and a program whose sandboxed runs recently ran
  // out of memory waits for its restart delay (SandboxRestartDamper,
  // out_of_memory.h). Prints the reason of a refusal (a shortage of memory
  // only if [report_short_of_memory]). The callers (programs_registry.spawn,
  // snapshot.launch) first collect every process's garbage when memory is
  // short (CROSS_PROCESS_GC: the sandboxes give their free heap pages back)
  // and refuse the start only if it is still short. Before, the floor was
  // checked only when a sandboxed heap grew: every (re)start of a sandbox
  // took its initial memory even at the floor.
  static SandboxStart sandbox_start_check(const uint8* program_id, bool report_short_of_memory);

  // The minimum time between two collections asked for by refusals at the
  // floor (take_floor_refusal).
  static const int64 FLOOR_COLLECTION_INTERVAL_US = 1000000;

  // Whether a message was refused at the sandbox heap floor
  // (message_floor_allows_locked) since the last collection this asked for,
  // and that collection is at least FLOOR_COLLECTION_INTERVAL_US ago. If so,
  // clears the refusal and returns true: the caller
  // (Scheduler::collect_idle_for_floor) collects the idle processes, so
  // that they give their free heap pages back. A refused send allocates
  // nothing, and below the floor a sandbox's own collections are of its own
  // heap only (it needs no new pages): before, the memory an idle process
  // held as garbage kept the system heap below the floor, and the
  // sandboxes' messages refused, until that process happened to run and
  // collect (in a device soak two workers made no progress for two minutes,
  // the idle trusted controller holding about 9 KB of garbage).
  static bool take_floor_refusal();

  // Whether an external allocation of [size] bytes leaves the sandbox heap
  // floor and the growth headroom free (see [sandbox_heap_room]).
  bool sandbox_floor_allows(word size) {
    word room = sandbox_heap_room();
    return room < 0 || size <= room;
  }

  bool should_allow_external_allocation(word size) {
    word max = object_heap_.max_external_allocation();
#if defined(TOIT_SANDBOX_RUST_GC_EXPERIMENT) && defined(TOIT_SANDBOX_RUST_GC_GEN)
    // EXPERIMENTAL (DEVICE-GEN.md stage 5, TOIT_SANDBOX_GC_YOUNG_EXT): the
    // young space is full: a minor collection first.
    if (object_heap_.rust_gen_external_refused(size)) max = -1;
#endif
    bool result = size >= 0 && size <= max;
    object_heap_.set_last_allocation_result(result ? ObjectHeap::ALLOCATION_SUCCESS : ObjectHeap::ALLOCATION_HIT_LIMIT);
    return result;
  }

  bool system_refused_memory() const {
    return object_heap_.system_refused_memory();
  }

  void register_external_allocation(word size) {
    object_heap_.register_external_allocation(size);
  }

  void unregister_external_allocation(word size) {
    object_heap_.unregister_external_allocation(size);
  }

  // Charges a received message's out-of-line blocks to the heap: [count]
  // accounting sizes (a byte array its length, a string its length + 1,
  // the sizes VmFinalizerNode::free_external_memory refunds). A heap with a
  // cap (a quota) admits them as one external allocation
  // (should_allow_external_allocation, as AllocationManager admits a
  // buffer); a heap without one takes them unchecked, as before. Charges
  // nothing unless the result is EXTERNALS_ADOPTED.
  ExternalAdmission adopt_external_allocations(const word* sizes, uword count);

  int64 bytes_allocated_delta() {
    int64 current = object_heap()->total_bytes_allocated();
    int64 result = current - last_bytes_allocated_;
    last_bytes_allocated_ = current;
    return result;
  }

  Profiler* profiler() const { return profiler_; }

  int install_profiler(int task_id) {
    ASSERT(profiler() == null);
    profiler_ = _new Profiler(task_id);
    if (profiler_ == null) return -1;
    return profiler()->allocated_bytes();
  }

  void uninstall_profiler() {
    Profiler* p = profiler();
    profiler_ = null;
    delete p;
  }

  inline bool on_program_heap(const HeapObject* object) {
    uword address = reinterpret_cast<uword>(object);
    uword start = reinterpret_cast<uword>(program_);
    return address >= start && address - start < program_heap_size_;
  }

  inline HeapObject* false_object() const { return false_object_; }
  inline HeapObject* true_object() const { return true_object_; }
  inline HeapObject* null_object() const { return null_; }

  // These root certificate functions should be guarded by the TLS mutex.
  void add_root_certificate(UnparsedRootCertificate* certificate, const Locker& locker) {
    root_certificates_.append(certificate);
  }

  bool already_has_root_certificate(const uint8* data, size_t length, const Locker& locker);

  UnparsedRootCertificateList& root_certificates(const Locker& locker) {
    return root_certificates_;
  }

  // Sets the timestamp for when this process just started running.
  void set_run_timestamp(int64 timestamp) {
    ASSERT(state_ == RUNNING);
    ASSERT(timestamp >= 0);
    run_timestamp_ = timestamp;
    progress_timestamp_.store(static_cast<uint32>(timestamp), std::memory_order_relaxed);
  }

  // Called by a long-running primitive of this process (install-time
  // verification: V2Verifier::verify_installed, before each method) to
  // tell the scheduler that it is making progress: the dead-lock check
  // (Scheduler::tick) then measures the time since the last report instead
  // of the time since the process started running. Only the time is
  // recorded (in microseconds, the low 32 bits: a 32-bit store, so the
  // scheduler's tick thread never reads a torn value); CPU time and the
  // run-time limits of policies still count the whole run.
  void note_progress(int64 now) {
    progress_timestamp_.store(static_cast<uint32>(now), std::memory_order_relaxed);
  }

  // The time since the process started running or last reported progress
  // (note_progress), whichever is later.
  int64 stalled_us(int64 now) const {
    int64 run_time = run_time_us(now);
    uint32 since_progress = static_cast<uint32>(now) - progress_timestamp_.load(std::memory_order_relaxed);
    return since_progress < run_time ? since_progress : run_time;
  }

  // The time since the process last started running or reported progress,
  // modulo 2^32 us (about 71 minutes): for a process that isn't running,
  // about how long it has been idle.
  int64 since_run_started_us(int64 now) const {
    return static_cast<uint32>(static_cast<uint32>(now) - progress_timestamp_.load(std::memory_order_relaxed));
  }

  // Clears the timestamp, so the process will not appear to have
  // been running for any time at all.
  void clear_run_timestamp() {
    ASSERT(state_ == RUNNING);
    run_timestamp_ = -1;
  }

  int64 run_time_us(int64 now) const {
    ASSERT(now >= 0);
    int64 timestamp = run_timestamp_;
    ASSERT(state_ == RUNNING || timestamp < 0);
    return timestamp < 0 ? 0 : (now - timestamp);
  }

  // Sets the current BCP variable.
  // We use this variable for bytecodes that could potentially hang, so we can
  // detect if a process is stuck.
  void set_current_bcp(uint8* bcp) {
    current_bcp_ = bcp;
  }

  uint8* current_bcp() const {
    return current_bcp_;
  }

 private:
  Process(Program* program, ProcessRunner* runner, ProcessGroup* group, SystemMessage* termination, InitialMemoryManager* initial_memory);
  // Appends the message to the mailbox. Returns false, without taking over
  // the message, if admission or a requested reply grant fails.
  bool _append_message(Message* message);
  // Called under the scheduler lock. A nonnegative reply_to grants the
  // receiver's group permission to reply if the message is accepted.
  bool _append_message(SystemMessage* message, int reply_to = -1);
  bool append_system_message_locked(SystemMessage* message, int reply_to);
  // The share of the messaging-restricted sender group [gid] in this
  // mailbox: the link that points to it, or to null when the group has no
  // message queued here (then the share would be added there).
  SenderShare** find_share_locked(int gid);

  // The memory of a message is charged to the sandbox heap floor if the
  // message is queued at a sandbox or comes from one (messaging-restricted
  // sender): such a message is refused when it would leave less than the
  // floor free (message_floor_allows_locked), except a message from an
  // unrestricted sender to a sandbox with an empty mailbox. Before, these
  // messages were bounded only by the mailbox quotas (on a device 128 KB per
  // sandboxed receiver, more than the free heap), outside the floor.
  bool is_floor_charged(SystemMessage* message) const;
  bool message_floor_allows_locked(SystemMessage* message, word size);
  // Host: the bytes of the floor-charged messages are part of the simulated
  // system heap (see system_free_bytes).
  void charge_simulated_message_locked(SystemMessage* message, word size);
  void uncharge_simulated_message_locked(SystemMessage* message, word size);

  // An RPC reply from an unrestricted sender (the system process, a trusted
  // provider) that this sandboxed process's mailbox refuses (quota or
  // floor) is replaced by an error reply ([id, true, "QUOTA_EXCEEDED",
  // null], MessageEncoder::encode_rpc_error_reply), so the call fails
  // instead of waiting forever. The error replies may exceed the quotas by
  // REPLY_NOTICE_ALLOWANCE replies and the floor by
  // REPLY_NOTICE_FLOOR_RESERVE bytes; beyond that the sandbox is ended
  // (lose_reply_locked). The refused reply itself stays with the sender (the
  // send returns false and the sender drops it).
  static const word REPLY_NOTICE_ALLOWANCE = 8;
  static const word REPLY_NOTICE_FLOOR_RESERVE = 1024;
  void queue_reply_notice_locked(SystemMessage* refused);
  // Ends this sandboxed process (SANDBOX_EXIT_REPLY_LOST) because a reply to
  // its call [id] was refused and no error reply could take its place: the
  // call would wait forever. The scheduler wakes it to take the kill
  // (Scheduler::send_message_from). Called with both locks held.
  void lose_reply_locked(int id);

  void _ensure_random_seeded();

  int const id_;
  uint32 next_task_id_;

  Program* program_;
  ProcessRunner* runner_;
  ProcessGroup* group_;
  const PrimitivePolicy* const policy_;

  // Mailbox accounting (system messages only), guarded by the process mutex.
  word mailbox_count_ = 0;
  word mailbox_bytes_ = 0;
  // The parts of the mailbox that messaging-restricted senders sent, one
  // share per sender group (SenderShare), linked in no particular order.
  SenderShare* shares_ = null;
  // All messaging-restricted senders' messages together. At a receiver
  // with mailbox quotas they get at most (RECEIVER_FACTOR - 1) times them,
  // so that a part of the mailbox always remains for trusted senders.
  word restricted_count_ = 0;
  word restricted_bytes_ = 0;

#ifndef TOIT_FREERTOS
  // Host: the bytes of this sandboxed process's heap counted in the
  // simulated system heap (see system_free_bytes), counted when the process
  // is created and updated when its heap grows (sandbox_heap_room) and
  // after each of its collections (count_simulated_heap).
  word simulated_heap_bytes_ = 0;
  void count_simulated_heap();
#endif

  word timer_count_ = 0;
  uint8 kill_exit_value_ = 0;
  int64 cpu_time_us_ = 0;

  uint8 priority_ = PRIORITY_NORMAL;
  uint8 target_priority_ = PRIORITY_NORMAL;

  uword program_heap_size_;

  Method entry_;
  Method spawn_method_;

  // The arguments (if any) are encoded as messages using the MessageEncoder.
  uint8* main_arguments_ = null;
  uint8* spawn_arguments_ = null;

  ObjectHeap object_heap_;
  int64 last_bytes_allocated_;

  MessageFIFO messages_;

  SystemMessage* termination_message_;

  bool random_seeded_;
  uint64 random_state0_;
  uint64 random_state1_;

#if defined(TOIT_WINDOWS)
  const wchar_t* current_directory_;
#else
  int current_directory_;
#endif

  uint32_t signals_;
  State state_;
  SchedulerThread* scheduler_thread_;

  bool construction_failed_ = false;
  bool idle_since_gc_ = true;
  HeapStats heap_stats_;
  bool heap_stats_requested_ = false;

  UnparsedRootCertificateList root_certificates_;

  Profiler* profiler_ = null;

  HeapObject* false_object_;
  HeapObject* true_object_;
  HeapObject* null_;

  ResourceGroupListFromProcess resource_groups_;

  int64 run_timestamp_ = -1;
  // The low 32 bits of the time of the last progress report (note_progress)
  // or of run_timestamp_, whichever is later.
  std::atomic<uint32> progress_timestamp_{0};
  uint8* current_bcp_ = null;

  friend class HeapObject;
  friend class Scheduler;
};

// A class to manage an allocation and its accounting in the external memory of
// the process.  When the object goes out of scope due to an error condition
// (early return) the allocation is freed and the accounting is updated to
// reflect that. When all conditions are checked and there will be no early
// return, call keep_result() on this object to disable its destructor.
class AllocationManager {
 public:
  explicit AllocationManager(Process* process)
    : ptr_(null)
    , size_(0)
    , process_(process) {}

  template<typename T>
  AllocationManager(Process* process, T* ptr, word size=0)
    : ptr_(void_cast(ptr))
    , size_(size)
    , process_(process) {
    process->register_external_allocation(size);
  }

  // Normally we would trigger a GC if too much is allocated externally, but on
  // desktop systems we sometimes want to be allowed to allocate without
  // worrying about triggering a GC in a complicated primitiive.
  void set_always_allow_external() {
    always_allow_external_ = true;
  }

  uint8* alloc(word length) {
    ASSERT(ptr_ == null);
    bool ok = always_allow_external_ || process_->should_allow_external_allocation(length);
    if (ok && !always_allow_external_ && !process_->sandbox_floor_allows(length)) {
      // As at the limit of the process: the primitive collects and retries.
      process_->object_heap()->set_last_allocation_result(ObjectHeap::ALLOCATION_HIT_LIMIT);
      ok = false;
    }
    if (!ok) {
      return null;
    }
    // Don't change this to use C++ array 'new' because that isn't compatible
    // with realloc.
    // Some allocators return null for malloc(0). Still provide an owned,
    // freeable pointer for empty external ByteArrays. Accounting tracks the
    // requested payload length, excluding allocator padding as usual.
    ptr_ = malloc(length == 0 ? 1 : length);
    if (ptr_ == null) {
      process_->object_heap()->set_last_allocation_result(ObjectHeap::ALLOCATION_OUT_OF_MEMORY);
    } else {
      process_->register_external_allocation(length);
      size_ = length;
    }

    return unvoid_cast<uint8*>(ptr_);
  }

  static uint8* reallocate(uint8* old_allocation, word new_size) {
    return unvoid_cast<uint8*>(::realloc(old_allocation, new_size));
  }

  uint8* calloc(word length, word size) {
    uint8* allocation = alloc(length * size);
    if (allocation != null) {
      ASSERT(size_ == length * size);
      memset(allocation, 0, size_);
    }
    return allocation;
  }

  ~AllocationManager() {
    if (ptr_ != null) {
      free(ptr_);
      process_->unregister_external_allocation(size_);
    }
  }

  uint8* keep_result() {
    void* result = ptr_;
    ptr_ = null;
    return unvoid_cast<uint8*>(result);
  }

 protected:
  void* ptr_;

 private:
  word size_;
  Process* process_;
  bool always_allow_external_ = false;
};

#ifdef TOIT_WINDOWS

class WideCharAllocationManager : public AllocationManager {
 public:
  WideCharAllocationManager(Process* process) : AllocationManager(process) {
    set_always_allow_external();
  }

  inline wchar_t* to_wcs(Blob* blob, word* length_return = null) {
    word utf_16_length = Utils::utf_8_to_16(blob->address(), blob->length());
    auto utf_16_string = unvoid_cast<uint16*>(this->calloc(utf_16_length + 1, sizeof(uint16)));
    Utils::utf_8_to_16(blob->address(), blob->length(), utf_16_string, utf_16_length);
    utf_16_string[utf_16_length] = 0;
    if (length_return) *length_return = utf_16_length;
    return reinterpret_cast<wchar_t*>(utf_16_string);
  }

  wchar_t* wcs_alloc(word length) {
    ASSERT(ptr_ == null);
    if (length <= INTERNAL_BUFFER_SIZE) {
      return buffer_;
    }
    return reinterpret_cast<wchar_t*>(alloc(length * sizeof(wchar_t)));
  }

 private:
  static const int INTERNAL_BUFFER_SIZE = 260;
  wchar_t buffer_[INTERNAL_BUFFER_SIZE];
};

#endif

} // namespace toit
