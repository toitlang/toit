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

#include "heap.h"
#include "linked.h"
#include "messaging.h"
#include "os.h"
#include "process.h"
#include "process_group.h"
#include "top.h"
#include "uuid.h"

namespace toit {

typedef LinkedList<SchedulerThread> SchedulerThreadList;

class SchedulerThread : public Thread, public SchedulerThreadList::Element {
 public:
  explicit SchedulerThread(Scheduler* scheduler)
      : Thread("Toit")
      , scheduler_(scheduler) {}

  ~SchedulerThread() {}

  Interpreter* interpreter() { return &interpreter_; }

  void entry();

 private:
  friend class Scheduler;

  // The scheduler lock protects this mark across GC requests and timeouts.
  // The calling thread's own process is never asked: it can't stop at a
  // preemption point while its thread waits for it in Scheduler::gc (a
  // primitive that collects, like mbedTLS's allocation hook, on a scheduler
  // thread); the wait would always time out.
  Process* mark_for_gc_preemption(Process* requester) {
    Process* running = interpreter()->process();
    Thread* current = Thread::current();
    gc_preemption_requested_ = running != null && running != requester && this != current;
    return gc_preemption_requested_ ? running : null;
  }

  bool take_gc_preemption_request() {
    bool requested = gc_preemption_requested_;
    gc_preemption_requested_ = false;
    return requested;
  }

  Scheduler* const scheduler_;
  Interpreter interpreter_;
  bool gc_preemption_requested_ = false;
};

class Scheduler {
 public:
  enum ExitReason {
    EXIT_NONE,
    EXIT_DONE,
    EXIT_RESET,
    EXIT_DEEP_SLEEP,
    EXIT_ERROR,
  };

  struct ExitState {
    ExitState() : reason(EXIT_NONE), value(0) {}
    explicit ExitState(ExitReason reason) : reason(reason), value(0) {}
    ExitState(ExitReason reason, int64 value) : reason(reason), value(value) {}

    ExitReason reason;
    int64 value;
  };

  Scheduler();
  ~Scheduler();

#ifdef TOIT_EMBEDDED
  // Run the boot program and wait for all processes to run to completion.
  ExitState run_boot_program(Program* program, int group_id);
#else
  // Run the boot program and wait for all processes to run to completion.
  ExitState run_boot_program(Program* program, char** argv, int group_id);

  // Run the boot program and wait for all processes to run to completion.
  ExitState run_boot_program(
    Program* program,
    SnapshotBundle system,  // It is then the responsibility of the system process to launch the application.
    SnapshotBundle application,
    char** argv,
    int group_id);
#endif

  // On success, takes ownership of the group, argument buffer and initial
  // memory and returns the root process ID. Allocation failure returns
  // INVALID_PROCESS_ID and ID exhaustion returns QUOTA_EXCEEDED_PROCESS_ID.
  int run_program(Program* program, MessageEncoder* arguments, ProcessGroup* group, InitialMemoryManager* initial_memory);

  // Run a new external program. Returns the process.
  Process* run_external(ProcessRunner* runner);

  // Send a system message. Returns an error code to signal whether the message was delivered.
  message_err_t send_system_message(SystemMessage* message);

  // Send message to the process by id. Returns an error code to signal whether the message was delivered.
  // Takes over the message (should not be freed on success or failure).
  // This only fails if the process id is invalid there are no retryable (allocation related) failures.
  message_err_t send_message(int process_id, Message* message, bool free_on_failure = true);

  // Send a message from a Toit process to the process with the given id,
  // or to the system process if the id is negative. Enforces the sender's
  // policy (allowed targets) and the mailbox quotas, and refuses the
  // scheduler's life-cycle notices (TERMINATED, SPAWNED) from any sender
  // (MESSAGE_PERMISSION_DENIED). Always takes over the message.
  message_err_t send_message_from(Process* sender, int process_id, SystemMessage* message);

  // Adds [target] to the allowed-target set of the group of the process
  // with id [pid]. Does nothing for groups whose policy doesn't restrict
  // messaging. Fails if there is no such process or if the set is full.
  enum GrantResult { GRANT_OK, GRANT_NO_SUCH_PROCESS, GRANT_QUOTA_EXCEEDED };
  GrantResult grant_send(int pid, int target);

  // Returns the policy kind of the process with the given id, or -1 if there
  // is no such process.
  int policy_kind(int pid);

  // Send notify message.
  void send_notify_message(ObjectNotifier* notifier);

  // Send a signal to a target process. Returns true if sender was able to
  // deliver the signal.
  bool signal_process(Process* sender, int target_id, Process::Signal signal);

  // On success, takes over the arguments and the initial memory and returns
  // the pid. Process quota or pid exhaustion, and a SPAWNED notice the system
  // process can't take (then nothing is started and the arguments stay with
  // the encoder), return QUOTA_EXCEEDED_PROCESS_ID; allocation failure
  // returns INVALID_PROCESS_ID.
  int spawn(Program* program, ProcessGroup* process_group, int priority,
            Method method, MessageEncoder* arguments, InitialMemoryManager* initial_memory);

  // Called under the scheduler lock. Returns INVALID_PROCESS_ID after exhaustion.
  int next_process_id();
  int next_group_id();

  // Returns the number of live processes.
  int process_count();

  // Run processes from the Scheduler, until all processes are complete.
  // This function should be run by all threads that should execute bytecode.
  void run(SchedulerThread* scheduler_thread);

  // Determine if a given program is still running.
  bool is_running(const Program* program);

  // Send a kill signal to all processes running the given program.
  bool kill(const Program* program);

  // Collects garbage from the given process or some of the non-running
  // processes in the system. Returns whether this call held the barrier of
  // a collection of every process (gc_cross_processes_): false when it
  // didn't try hard, or another collection of every process was under way
  // (it then collected only [process]).
  bool gc(Process* process, bool malloc_failed, bool try_hard);

  // For a thread that is not a scheduler thread and that wants memory: the
  // NimBLE host's callbacks, the mbedTLS allocation hook on the TLS thread,
  // a task of an external component calling the C API. Performs
  // gc(null, true, true) (every idle or preempted process, trying hard),
  // but on a scheduler thread: the caller posts a request, wakes or
  // preempts the scheduler threads, and waits until a scheduler thread has
  // run a collection that started after the request (or, if a collection
  // of every process is under way when it asks, until that one finished:
  // in place, the call did nothing then). So the collection
  // needs a scheduler thread's stack, not the caller's. The wait is
  // bounded: if no scheduler thread takes the request within
  // GC_HAND_OFF_TAKE_US (all of them busy in primitives, for example one
  // waiting for a lock that the caller holds), or the collection hasn't
  // finished within GC_HAND_OFF_TOTAL_US, returns false without a
  // collection for this caller; the caller's allocation then fails.
  // On a scheduler thread, and on hosts before the first scheduler thread
  // starts, collects on the calling thread as gc() does, and returns true.
  // Once the VM exits (an exit reason is set), returns false without a
  // collection, and a caller that waits gives up. The caller needs a
  // Thread (ExternalThreadScope) whose timed waits work
  // (OS::prepare_timed_wait). It must not hold the scheduler lock or a lock
  // of a higher level.
  bool gc_on_scheduler_thread();
  static const int64 GC_HAND_OFF_TAKE_US = 1000000;
  static const int64 GC_HAND_OFF_TOTAL_US = 3000000;

  // Called by process_send after a refused send. If a message was refused
  // at the sandbox heap floor (Process::take_floor_refusal: at most once
  // a second), collects, trying hard, the processes that are idle and
  // haven't run for FLOOR_IDLE_US: their garbage keeps the system heap
  // below the floor, and an idle process doesn't collect its heap. Busy
  // processes are left alone: compacting them over and over (a collection
  // of every process each second while the floor refuses) fragmented the
  // system heap on a classic ESP32 (largest free block 8-12 KB instead of
  // 20-24 KB), which ended sandboxes and failed installs.
  void collect_idle_for_floor();
  static const int64 FLOOR_IDLE_US = 1000000;

  // Profiler support.
  void activate_profiler(Process* process) { notify_profiler(1); }
  void deactivate_profiler(Process* process) { notify_profiler(-1); }

  // Process priority support.
  int get_priority(int pid);
  bool set_priority(int pid, uint8 priority);

  // Primitive support.

  // Fills in an array with stats for the process with the given ids.
  // Returns an exception if the process doesn't exist, the array otherwise.
  Object* process_stats(Array* array, int group_id, int process_id, Process* calling_process);

  static const int INVALID_PROCESS_ID = -1;
  // The group process quota or the scheduler's process ID space is exhausted.
  static const int QUOTA_EXCEEDED_PROCESS_ID = -2;

  bool is_locked() const { return OS::is_locked(mutex_); }
  bool is_boot_process(Process* process) const { return boot_process_ == process; }

  // Returns the id of the boot process, or INVALID_PROCESS_ID if there is none.
  int boot_process_id();

  // Whether an allocation of [process] that failed after the collections
  // gets a full heap report now: always for the system process, else at
  // most once per OutOfMemoryReportLimiter::INTERVAL_US per process group.
  // If so, [suppressed] is set to the number of failures of the group that
  // were not reported since its last report.
  bool should_report_allocation_failure(Process* process, word* suppressed);

  // The owner of the heap chunks that [iterate_process_chunks] reports,
  // copied under the scheduler lock. A process can be deleted as soon as
  // the lock is released (Scheduler::terminate_process unlocks around the
  // deletion, and its process group and program can go with it), so a walk
  // must not keep pointers to the process or its program.
  struct ProcessChunkOwner {
    int pid;
    bool is_boot_process;
    uint8 program_id[UUID_SIZE];
  };
  typedef void ProcessChunkCallback(void* context, const ProcessChunkOwner* owner, uword address, uword size);

  // Calls [callback] for every heap chunk of every process, holding the
  // scheduler lock (and each process's heap lock while its chunks are
  // reported). The callback runs with the locks held: it must not allocate,
  // print or take the scheduler lock. Doesn't allocate. Must not be called
  // with a lock of a higher level than the scheduler's held (a thread that
  // holds the scheduler lock may call it: the Locker is reentrant).
  void iterate_process_chunks(void* context, ProcessChunkCallback* callback);

 private:
  // Introduce a new process to the scheduler. The scheduler will not terminate until
  // all processes has completed.
  void new_process(Locker& locker, Process* process);
  void add_process(Locker& locker, Process* process);
  void run_process(Locker& locker, Process* process, SchedulerThread* scheduler_thread);
  void terminate_process(Locker& locker, Process* process, uint8 exit_value);

  // Update the priority of a process. This may cause preemption of the process
  // or it may move the process to another ready queue.
  void update_priority(Locker& locker, Process* process, uint8 value);

  // Profiler support.
  void notify_profiler(int change);
  void notify_profiler(Locker& locker, int change);

  // Suspend/resume support for processes. Allows other threads to temporarily suspend
  // a process and remove it from the ready list (if it's not idle). Resuming a process
  // puts the threads back into its original state, modulo idle->scheduled transitions that
  // are still supported while the process is suspended.
  void gc_suspend_process(Locker& locker, Process* process);
  int request_gc_preemption(Process* process);
  void acknowledge_gc_preemption(SchedulerThread* worker);
  void select_gc_targets(Locker& locker, ProcessListFromScheduler* targets, bool cross_owner);
  bool claim_gc_target(Locker& locker, Process* target, bool doing_cross_process_gc);
  void scan_gc_target(Process* target, bool try_hard);
  size_t scan_gc_targets(ProcessListFromScheduler& targets, bool try_hard);
  void resume_gc_targets(Locker& locker, ProcessListFromScheduler* targets);
  void gc_resume_process(Locker& locker, Process* process);

  // Check if a cross-process GC is in process and wait for it to complete if so. After
  // waiting transition to the new state.
  void wait_for_any_gc_to_complete(Locker& locker, Process* process, Process::State new_state);

  // Runs the collection that gc_on_scheduler_thread requested, on the
  // calling scheduler thread (between two processes).
  void serve_gc_request(Locker& locker);

  // The state of a gc_on_scheduler_thread call between its waits.
  struct GcHandOff {
    // Waits for the collection of every process that was under way when
    // the call came, not for a requested one.
    bool cross;
    // For [cross]: gc_cross_collections_finished_ when the call came.
    uint32 seen;
    // The requested collection the call waits for (not [cross]).
    uint32 ticket;
    // When the call came (OS::get_monotonic_time).
    int64 start;
  };
  enum GcHandOffStep {
    GC_HAND_OFF_IN_PLACE,   // Collect on the calling thread.
    GC_HAND_OFF_COLLECTED,  // Done: a collection served the call.
    GC_HAND_OFF_FAILED,     // Done: no collection for the call.
    GC_HAND_OFF_WAIT,       // Wait on gc_condition_, then continue.
  };
  // The steps of gc_on_scheduler_thread, under the scheduler lock: the
  // first (it posts the request), and the one after each wait. For
  // GC_HAND_OFF_WAIT they set [wait_us] to the time to wait (> 0).
  GcHandOffStep start_gc_hand_off(Thread* current, GcHandOff* hand_off, int64* wait_us);
  GcHandOffStep continue_gc_hand_off(GcHandOff* hand_off, int64* wait_us);

  SchedulerThread* start_thread(Locker& locker);

  void process_ready(Process* process);
  void process_ready(Locker& locker, Process* process);
  Process* dequeue_ready_process();
  void wake_worker_for_ready_process(Locker& locker, uint8 priority);

  bool has_exit_reason() { return exit_state_.reason != EXIT_NONE; }

  message_err_t send_system_message(Locker& locker, SystemMessage* message);

  void terminate_execution(Locker& locker, ExitState exit);

  Scheduler::ExitState launch_program(Locker& locker, Process* process);

  Process* find_process(Locker& locker, int pid);

  Process* new_boot_process(Locker& locker, Program* program, int group_id);
  SystemMessage* new_process_message(SystemMessage::Type type, int gid);

  static const int TICK_PERIOD_US = 100 * 1000;          // 100 ms.
#ifdef TOIT_EMBEDDED
  static const int TICK_PERIOD_PROFILING_US = 10 * 100;  // 10 ms.
#else
  static const int TICK_PERIOD_PROFILING_US = 500;       // 0.5 ms.
#endif

  // Called by the launch thread to signal that time has passed.
  // The tick is used to drive process preemption.
  void tick(Locker& locker, int64 now);
  void tick_schedule(Locker& locker, int64 now, bool reschedule);

  // Get the time for the next tick for process preemption.
  int64 tick_next() const { return next_tick_; }

  Mutex* mutex_;
  ConditionVariable* has_processes_;
  ConditionVariable* has_threads_;
  ExitState exit_state_;

  // Condition variable used for gc_cross_processes_, gc_waiting_for_preemption_
  // and the collections requested by gc_on_scheduler_thread.
  ConditionVariable* gc_condition_;

  // A collection requested by gc_on_scheduler_thread that no scheduler
  // thread has started yet: gc_request_untaken_ > 0.
  bool gc_request_pending_ = false;
  // A scheduler thread is running a requested collection.
  bool gc_request_serving_ = false;
  // Threads waiting in gc_on_scheduler_thread for a requested collection
  // that no scheduler thread has started yet (each waits for the one
  // numbered gc_requests_started_ + 1). The threads whose collection was
  // started are not counted: a request is withdrawn when the last thread
  // that waits for it gives up.
  int gc_request_untaken_ = 0;
  // Requested collections started / finished (wrapping counters).
  uint32 gc_requests_started_ = 0;
  uint32 gc_requests_finished_ = 0;

  // Are we currently doing a cross-process GC?
  bool gc_cross_processes_;
  // The collections of every process that finished (gc() released
  // gc_cross_processes_; a wrapping counter). A thread that waits for the
  // collection under way compares it: when the barrier is released and taken
  // again before the thread runs, the flag alone would make it wait for the
  // second collection too.
  uint32 gc_cross_collections_finished_ = 0;

  // Number of OS threads that we're waiting for to be preempted for GC.
  int gc_waiting_for_preemption_;

  // Statistics (wrapping counters, under the lock; printed by the ESP32's
  // diagnostic heartbeat): the gc_on_scheduler_thread calls that gave up
  // (at their deadline, or at exit) waiting for a collection under way,
  // for a requested collection that no scheduler thread had started, and
  // for one that was started; and the collections of every process whose
  // wait for the running processes to stop timed out (1 s). The requested
  // collections that were served are gc_requests_finished_. Static: there
  // is one scheduler, and members would grow the object every model
  // checker job that includes this header encodes.
  static uint32 gc_hand_off_give_ups_under_way_;
  static uint32 gc_hand_off_give_ups_untaken_;
  static uint32 gc_hand_off_give_ups_taken_;
  static uint32 gc_preemption_timeouts_;

  int num_processes_;
  int next_group_id_;
  int next_process_id_;
  int64 next_tick_ = 0;

  enum : int { NUMBER_OF_READY_QUEUES = 5 };
  ProcessListFromScheduler ready_queue_[NUMBER_OF_READY_QUEUES];
  int ready_count_ = 0;

  ProcessListFromScheduler& ready_queue(uint8 priority) {
    return ready_queue_[compute_ready_queue_index(priority)];
  }

  static int compute_ready_queue_index(uint8 priority) {
    if (priority == Process::PRIORITY_CRITICAL) return 0;
    if (priority >= 171) return 1;
    if (priority >= 85) return 2;
    if (priority != Process::PRIORITY_IDLE) return 3;
    return 4;
  }

  int num_threads_;
  int max_threads_;
  SchedulerThreadList threads_;

  // Keep track of the number of ready processes with an active profiler.
  int num_profiled_processes_ = 0;

  // The number of live processes whose policy limits their run time or CPU
  // time (see PolicyQuotas::limits_run_time).
  int num_run_time_limited_processes_ = 0;

  // Keep track of the boot process if it still alive.
  Process* boot_process_;
  // Set while terminate_process deletes the former boot process, before its
  // termination message is sent. Its exit value decides the exit state.
  bool boot_process_exiting_ = false;

  // The scheduler keeps track of all live process groups. The linked
  // list is only manipulated while holding the scheduler mutex.
  ProcessGroupList groups_;

  friend class Process;
};

} // namespace toit
