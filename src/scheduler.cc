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

#include "resource.h"
#include "flags.h"
#include "interpreter.h"
#include "objects_inline.h"
#include "os.h"
#include "process.h"
#include "process_group.h"
#include "scheduler.h"
#include "vm.h"

#include  <stdio.h>
#include  <signal.h>
#include  <stdlib.h>

#ifdef TOIT_FREERTOS
#include <freertos/FreeRTOS.h>
#endif  // TOIT_FREERTOS


namespace toit {

// The maximum amount of us a process is allowed to run without
// returning to the scheduler.
static const int64 PROCESS_MAX_RUN_TIME_US = 10 * 1000 * 1000;

#ifdef TOIT_ESP32
static const bool PROCESS_MAX_RUN_TIME_ENFORCE = true;
#else
static const bool PROCESS_MAX_RUN_TIME_ENFORCE = false;
#endif

void SchedulerThread::entry() {
  scheduler_->run(this);
}

Scheduler::Scheduler()
    : mutex_(OS::allocate_mutex(2, "Scheduler"))
    , has_processes_(OS::allocate_condition_variable(mutex_))
    , has_threads_(OS::allocate_condition_variable(mutex_))
    , gc_condition_(OS::allocate_condition_variable(mutex_))
    , gc_cross_processes_(false)
    , gc_waiting_for_preemption_(0)
    , num_processes_(0)
    , next_group_id_(0)
    , next_process_id_(0)
    , num_threads_(0)
    , max_threads_(OS::num_cores())
    , boot_process_(null) {
  Locker locker(mutex_);
#ifdef TOIT_EMBEDDED
  // On embedded systems we start the scheduler threads immediately to avoid
  // handling allocation failures when starting them later.
  while (num_threads_ < max_threads_) {
    start_thread(locker);
  }
#endif
}

Scheduler::~Scheduler() {
  for (int i = 0; i < NUMBER_OF_READY_QUEUES; i++) {
    ASSERT(ready_queue_[i].is_empty());
  }
  ASSERT(groups_.is_empty());
  ASSERT(threads_.is_empty());
  OS::dispose(gc_condition_);
  OS::dispose(has_threads_);
  OS::dispose(has_processes_);
  OS::dispose(mutex_);
}

SystemMessage* Scheduler::new_process_message(SystemMessage::Type type, int gid) {
  uint8* data = unvoid_cast<uint8*>(malloc(MESSAGING_PROCESS_MESSAGE_SIZE));
  if (data == NULL) return NULL;

  // We must encode a proper message in the data. Otherwise, we cannot free it
  // later without running into issues when we traverse the data to find pointers
  // to external memory areas.
  MessageEncoder::encode_process_message(data, 0);  // Does not take over data.

  SystemMessage* result = _new SystemMessage(type, gid, -1, data);  // Takes over data.
  if (result == null) {
    free(data);
  }
  return result;
}

Process* Scheduler::new_boot_process(Locker& locker, Program* program, int group_id) {
  InitialMemoryManager manager;
  { // Allocation takes the memory lock which must happen without holding
    // the scheduler lock.
    Unlocker unlocker(locker);
    bool ok = manager.allocate();
    // We assume that the allocation succeeds since we can't run out of
    // memory while booting.
    ASSERT(ok);
  }

  ProcessGroup* group = ProcessGroup::create(group_id, program);
  SystemMessage* termination = new_process_message(SystemMessage::TERMINATED, group_id);
  manager.global_variables = program->global_variables.copy();
  ASSERT(manager.global_variables);  // Booting system.
  Process* process = _new Process(program, group, termination, &manager);
  ASSERT(process);
  // Start the boot process with a high priority. It can always
  // be adjusted later if necessary.
  update_priority(locker, process, Process::PRIORITY_HIGH);
  return process;
}

#ifdef TOIT_EMBEDDED

Scheduler::ExitState Scheduler::run_boot_program(Program* program, int group_id) {
  Locker locker(mutex_);
  Process* process = new_boot_process(locker, program, group_id);
  return launch_program(locker, process);
}

#else

Scheduler::ExitState Scheduler::run_boot_program(Program* program, char** argv, int group_id) {
  Locker locker(mutex_);
  Process* process = new_boot_process(locker, program, group_id);
  process->set_main_arguments(argv);
  return launch_program(locker, process);
}

Scheduler::ExitState Scheduler::run_boot_program(
    Program* program,
    SnapshotBundle system,
    SnapshotBundle application,
    char** argv,
    int group_id) {
  Locker locker(mutex_);
  Process* process = new_boot_process(locker, program, group_id);
  process->set_main_arguments(argv);
  process->set_spawn_arguments(system, application);
  return launch_program(locker, process);
}

#endif

Scheduler::ExitState Scheduler::launch_program(Locker& locker, Process* process) {
  ProcessGroup* group = process->group();
  Interpreter interpreter;
  interpreter.activate(process);
  interpreter.prepare_process();
  interpreter.deactivate();
  process->mark_as_priviliged();
  ASSERT(process->is_privileged());

  // Update the state and start the boot process.
  ASSERT(boot_process_ == null);
  groups_.prepend(group);
  boot_process_ = process;
  add_process(locker, process);

  tick_schedule(locker, OS::get_monotonic_time(), true);
  while (num_processes_ > 0 && num_threads_ > 0) {
    int64 time = OS::get_monotonic_time();
    int64 next = tick_next();
    if (time >= next) {
      tick(locker, time);
    } else {
      int64 delay_us = next - time;
      OS::wait_us(has_threads_, delay_us);
    }
  }

  if (!has_exit_reason()) {
    exit_state_.reason = EXIT_DONE;
    OS::signal_all(gc_condition_);
  }

  while (SchedulerThread* thread = threads_.remove_first()) {
    Unlocker unlock(locker);
    thread->join();
    delete thread;
  }

  for (int i = 0; i < NUMBER_OF_READY_QUEUES; i++) {
    ProcessListFromScheduler& ready_queue = ready_queue_[i];
    while (ready_queue.remove_first()) {
      // Clear out the list of ready processes, so we don't have any dangling
      // pointers to processes that we delete in a moment.
      ready_count_--;
    }
  }

  while (ProcessGroup* group = groups_.remove_first()) {
    while (Process* process = group->processes().remove_first()) {
      Unlocker unlock(locker);
      delete process;
    }
    delete group;
  }

  return exit_state_;
}

int Scheduler::next_group_id() {
  Locker locker(mutex_);
  return next_group_id_++;
}

int Scheduler::run_program(Program* program, MessageEncoder* arguments, ProcessGroup* group, InitialMemoryManager* initial_memory) {
  Locker locker(mutex_);
  SystemMessage* termination = new_process_message(SystemMessage::TERMINATED, group->id());
  if (termination == null) {
    return INVALID_PROCESS_ID;
  }
  Process* process = _new Process(program, group, termination, initial_memory);  // Takes over initial_memory.
  if (process == null) {
    delete termination;
    return INVALID_PROCESS_ID;
  }
  process->set_main_arguments(arguments->take_buffer());  // Neuters the encoder.

  Interpreter interpreter;
  interpreter.activate(process);
  interpreter.prepare_process();
  interpreter.deactivate();

  groups_.append(group);
  add_process(locker, process);
  return process->id();
}

Process* Scheduler::run_external(ProcessRunner* runner) {
  int group_id = next_group_id();
  Locker locker(mutex_);
  ProcessGroup* group = ProcessGroup::create(group_id, null);
  if (group == null) return null;
  SystemMessage* termination = new_process_message(SystemMessage::TERMINATED, group_id);
  if (termination == null) {
    delete group;
    return null;
  }
  Process* process = _new Process(runner, group, termination);
  if (process == null) {
    delete group;
    delete termination;
    return null;
  }
  groups_.append(group);
  // It is important that we let the runner know the process before
  // we add the process and start scheduling it. This way, we can
  // be sure that we never call ProcessRunner::run() before the
  // process has been registered.
  runner->set_process(process);
  add_process(locker, process);
  return process;
}

message_err_t Scheduler::send_system_message(SystemMessage* message) {
  Locker locker(mutex_);
  return send_system_message(locker, message);
}

message_err_t Scheduler::send_message(int process_id, Message* message, bool free_on_failure) {
  Locker locker(mutex_);
  Process* p = find_process(locker, process_id);
  if (p == null) {
    if (free_on_failure) delete message;
    return MESSAGE_NO_SUCH_RECEIVER;
  }
  p->_append_message(message);
  process_ready(locker, p);
  return MESSAGE_OK;
}

message_err_t Scheduler::send_system_message(Locker& locker, SystemMessage* message) {
  if (boot_process_ != null) {
    boot_process_->_append_message(message);
    process_ready(locker, boot_process_);
    return MESSAGE_OK;
  }

  // Default processing of system messages.
  switch (message->type()) {
    case SystemMessage::TERMINATED:
      // While the boot process is being deleted, its own termination message,
      // sent after that, decides the exit state (see run_process).
      if (boot_process_exiting_) break;
      int value;
      if (MessageDecoder::decode_process_message(message->data(), &value)) {
        ExitReason reason = (value == 0) ? EXIT_DONE : EXIT_ERROR;
        terminate_execution(locker, ExitState(reason, value));
      }
      break;
    case SystemMessage::SPAWNED: {
      // Do nothing. With no boot process, we don't care about newly spawned processes.
      break;
    }
    default:
      // Nobody handles other system messages without a boot process, so
      // we drop them. Processes can still send them: when the boot process
      // has terminated, the other processes keep running until they are
      // stopped.
      break;
  }

  delete message;
  return MESSAGE_OK;
}

void Scheduler::send_notify_message(ObjectNotifier* notifier) {
  Locker locker(mutex_);
  Process* process = notifier->process();
  if (process->state() == Process::TERMINATING) return;
  process->_append_message(notifier->message());
  process_ready(locker, process);
}

bool Scheduler::signal_process(Process* sender, int target_id, Process::Signal signal) {
  if (sender != boot_process_) return false;

  Locker locker(mutex_);
  Process* target = find_process(locker, target_id);
  if (target == null) return false;

  target->signal(signal);
  process_ready(locker, target);
  return true;
}

int Scheduler::spawn(Program* program, ProcessGroup* process_group, int priority,
                     Method entry, Method method, MessageEncoder* arguments,
                     InitialMemoryManager* initial_memory, bool is_new_group) {
  Locker locker(mutex_);

  SystemMessage* termination = new_process_message(SystemMessage::TERMINATED, process_group->id());
  if (!termination) return INVALID_PROCESS_ID;

  // Allocate both messages before creating the process: the process takes over
  // the termination message and the arguments, and registers itself with the group.
  SystemMessage* spawned = new_process_message(SystemMessage::SPAWNED, process_group->id());
  if (!spawned) {
    delete termination;
    return INVALID_PROCESS_ID;
  }

  // Takes over the initial_memory.
  Process* process = _new Process(program, process_group, termination, entry, method, initial_memory);
  if (!process) {
    delete spawned;
    delete termination;
    return INVALID_PROCESS_ID;
  }
  process->set_spawn_arguments(arguments->take_buffer());  // Neuters the encoder.

  if (is_new_group) groups_.append(process_group);
  int pid = process->id();
  spawned->set_pid(pid);
  // Send the SPAWNED message before returning from the call to spawn. This is necessary
  // to make sure the system doesn't conclude that there are no processes left just after
  // spawning, but before the spawned process starts up.
  send_system_message(locker, spawned);
  if (priority != -1) process->set_target_priority(priority);
  new_process(locker, process);
  return pid;
}

void Scheduler::new_process(Locker& locker, Process* process) {
  Interpreter interpreter;
  interpreter.activate(process);
  interpreter.prepare_process();
  interpreter.deactivate();

  add_process(locker, process);
}

// Make sure we compute a unique id for each call.
int Scheduler::next_process_id() {
  ASSERT(is_locked());
  if (next_process_id_ == INVALID_PROCESS_ID) next_process_id_++;
  return next_process_id_++;
}

int Scheduler::process_count() {
  Locker locker(mutex_);
  return num_processes_;
}

void Scheduler::run(SchedulerThread* scheduler_thread) {
  Locker locker(mutex_);

  // Once started, a SchedulerThread continues to run until the whole system
  // is shutting down with an exit reason. This makes it possible to preallocate
  // all OS threads at startup on platforms that may have a hard time starting
  // such threads later due to memory pressure.
  while (!has_exit_reason()) {
    // Service the platform watchdog (a no-op where there is none).
    OS::feed_watchdog();

    // A thread that is not a scheduler thread waits for a collection
    // (gc_on_scheduler_thread). One at a time: a second thread runs
    // processes meanwhile.
    if (gc_request_pending_ && !gc_request_serving_) {
      serve_gc_request(locker);
      continue;
    }

    if (ready_count_ == 0) {
      OS::wait(has_processes_);
      continue;
    }

    Process* process = null;
    for (int i = 0; i < NUMBER_OF_READY_QUEUES; i++) {
      ProcessListFromScheduler& ready_queue = ready_queue_[i];
      if (ready_queue.is_empty()) continue;
      process = ready_queue.remove_first();
      ready_count_--;
      break;
    }
    ASSERT(process->state() == Process::SCHEDULED);

    if (ready_count_ > 0) {
      // Notify potential other thread that there are more processes ready.
      OS::signal(has_processes_);
    }

    run_process(locker, process, scheduler_thread);
  }

  // Notify potential other thread, that no more processes are left.
  OS::signal(has_processes_);

  num_threads_--;

  OS::signal(has_threads_);
}

bool Scheduler::is_running(const Program* program) {
  Locker locker(mutex_);
  for (ProcessGroup* group : groups_) {
    if (group->program() == program) {
      return true;
    }
  }
  return false;
}

void Scheduler::kill(int process_id) {
  Locker locker(mutex_);
  Process* process = find_process(locker, process_id);
  if (process == null) return;
  process->signal(Process::KILL);
  process_ready(locker, process);
}

bool Scheduler::kill(const Program* program) {
  Locker locker(mutex_);
  for (ProcessGroup* group : groups_) {
    if (group->program() != program) continue;
    for (Process* p : group->processes_) {
      p->signal(Process::KILL);
      process_ready(locker, p);
    }
    return true;
  }
  return false;
}

void Scheduler::gc(Process* process, bool malloc_failed, bool try_hard) {
  bool doing_idle_process_gc = try_hard || malloc_failed || (process && process->system_refused_memory());
  bool doing_cross_process_gc = false;
  bool other_thread_does_cross_process_gc = false;
  uint32 other_gc_finished = 0;
  // Avoid getting time if we don't need it.  Best-case scavenges
  // are around 1us on desktop and this call is surprisingly expensive.
  uint64 start = try_hard ? OS::get_monotonic_time() : 0;
#ifdef TOIT_GC_LOGGING
  bool is_boot_process = process && VM::current()->scheduler()->is_boot_process(process);
#endif

  if (try_hard) {
    Locker locker(mutex_);
    if (gc_cross_processes_) {
      doing_idle_process_gc = false;
      other_thread_does_cross_process_gc = true;
      other_gc_finished = cross_process_gcs_finished_;
      // If this thread runs a process, the other thread waits for it to stop.
      // Tell it to go on without us right away so we can collect our own
      // process in parallel instead of serializing both GCs.
      Thread* current = Thread::current();
      for (SchedulerThread* thread : threads_) {
        if (thread == current) stop_awaiting_thread(locker, thread);
      }
    } else {
      doing_cross_process_gc = true;
      gc_cross_processes_ = true;
      ASSERT(gc_waiting_for_preemption_ == 0);

      for (SchedulerThread* thread : threads_) {
        // The calling thread cannot stop at a preemption point while it
        // waits here: its process is inside a primitive (mbedTLS's
        // allocation hook collects with no requesting process).
        if (thread == Thread::current()) continue;
        Process* running_process = thread->interpreter()->process();
        if (running_process != null && running_process != process) {
          running_process->signal(Process::PREEMPT);
          thread->set_awaited_by_gc(true);
          gc_waiting_for_preemption_++;
        }
      }

      // We try to get the processes currently running on the OS threads
      // to be preempted, but since we only GC them if we can get them to
      // be "suspendable" or "suspended" later, we can live with this
      // timing out and not succeeding.
      int64 deadline = start + 1000000LL;  // Wait for up to 1 second.
      while (gc_waiting_for_preemption_ > 0) {
        if (!OS::wait_us(gc_condition_, deadline - OS::get_monotonic_time())) {
#ifdef TOIT_GC_LOGGING
          printf("[gc @ %p%s | timed out waiting for %d processes to stop]\n",
              process, is_boot_process ? "*" : " ",
              gc_waiting_for_preemption_);
#endif
          for (SchedulerThread* thread : threads_) stop_awaiting_thread(locker, thread);
        }
      }
    }
  }

  int gcs = 0;
  USE(gcs);
  if (doing_idle_process_gc) {
    ProcessListFromScheduler targets;
    { Locker locker(mutex_);
      for (ProcessGroup* group : groups_) {
        for (Process* target : group->processes()) {
          if (claim_gc_target(locker, target, doing_cross_process_gc)) {
            targets.append(target);
          }
        }
      }
    }

    for (Process* target : targets) {
      GcType type = target->gc(try_hard);
      if (type != NEW_SPACE_GC) {
        Locker locker(mutex_);
        target->set_idle_since_gc(true);
      }
      gcs++;
    }

    { Locker locker(mutex_);
      while (!targets.is_empty()) {
        Process* target = targets.remove_first();
        if (target->state() != Process::SUSPENDED_AWAITING_GC) {
          gc_resume_process(locker, target);
        }
      }
    }
  }

  if (process && process->program() != null) {
    // Not external process.
    process->gc(try_hard);
  }

  if (other_thread_does_cross_process_gc) {
    // The garbage of the other processes is only gone when the other thread is
    // done. Without waiting, the caller would try its allocation too early, and
    // that is its last attempt.
    Locker locker(mutex_);
    wait_for_other_cross_process_gc(locker, other_gc_finished);
  }

  if (doing_cross_process_gc) {
    Locker locker(mutex_);
    gc_cross_processes_ = false;
    cross_process_gcs_finished_++;
#ifdef TOIT_GC_LOGGING
    int64 microseconds = OS::get_monotonic_time() - start;
    printf("[gc @ %p%s | cross process gc with %d gcs, took %d.%03dms]\n",
        process, VM::current()->scheduler()->is_boot_process(process) ? "*" : " ",
        gcs + 1,
        static_cast<int>(microseconds / 1000),
        static_cast<int>(microseconds % 1000));
#endif
    OS::signal_all(gc_condition_);
  }
}

bool Scheduler::gc_on_scheduler_thread() {
  Thread* current = Thread::current();
  { Locker locker(mutex_);
    bool here = false;
    for (SchedulerThread* thread : threads_) {
      if (thread == current) here = true;
    }
    if (!here && (num_threads_ == 0 || has_exit_reason())) {
      // No scheduler thread can serve a hand-off (none has started yet, or
      // the VM is shutting down). Never run a cross-process collection on a
      // foreign thread's stack.
      return false;
    }
    if (!here && gc_cross_processes_) {
      // A collection of every process is under way (an interpreter's that
      // tries hard, or a requested one). Waiting for that collection
      // instead of a new one keeps the caller's wait, and the locks it holds
      // meanwhile (the BLE callbacks hold the BLE lock), at one collection.
      int64 deadline = OS::get_monotonic_time() + GC_HAND_OFF_TOTAL_US;
      while (gc_cross_processes_) {
        int64 now = OS::get_monotonic_time();
        if (now >= deadline || has_exit_reason()) return false;
        OS::wait_us(gc_condition_, deadline - now);
      }
      return true;
    }
    if (!here) {
      // A collection that starts after this point serves this request: the
      // one numbered [ticket], or any later one.
      uint32 ticket = gc_requests_started_ + 1;
      gc_request_pending_ = true;
      gc_request_waiters_++;
      // Get a scheduler thread back to its loop: wake the idle ones,
      // preempt the processes the others run. (A thread inside a primitive
      // or an external process's runner comes back when that returns.)
      for (SchedulerThread* thread : threads_) {
        Process* running = thread->interpreter()->process();
        if (running != null) running->signal(Process::PREEMPT);
      }
      OS::signal_all(has_processes_);
      int64 start = OS::get_monotonic_time();
      while (true) {
        if (static_cast<int32>(gc_requests_finished_ - ticket) >= 0) {
          gc_request_waiters_--;
          return true;
        }
        bool taken = static_cast<int32>(gc_requests_started_ - ticket) >= 0;
        int64 deadline = start + (taken ? GC_HAND_OFF_TOTAL_US : GC_HAND_OFF_TAKE_US);
        int64 now = OS::get_monotonic_time();
        if (now >= deadline || has_exit_reason()) {
          // Withdraw the request unless another thread waits for it too.
          if (--gc_request_waiters_ == 0) gc_request_pending_ = false;
          return false;
        }
        OS::wait_us(gc_condition_, deadline - now);
      }
    }
  }
  gc(null, /* malloc_failed = */ true, /* try_hard = */ true);
  return true;
}

void Scheduler::serve_gc_request(Locker& locker) {
  ASSERT(gc_request_pending_ && !gc_request_serving_);
  gc_request_pending_ = false;
  gc_request_serving_ = true;
  gc_requests_started_++;
  { Unlocker unlock(locker);
    // This thread runs no process: the collection is the one the requester
    // would have run on its own thread.
    gc(null, /* malloc_failed = */ true, /* try_hard = */ true);
  }
  gc_request_serving_ = false;
  gc_requests_finished_++;
  OS::signal_all(gc_condition_);
}

void Scheduler::add_process(Locker& locker, Process* process) {
  num_processes_++;
  process_ready(locker, process);
}

Object* Scheduler::process_stats(Array* array, int group_id, int process_id, Process* calling_process) {
  Locker locker(mutex_);
  ProcessGroup* group = null;
  for (auto g : groups_) {
    if (g->id() == group_id) group = g;
  }
  if (group == null) return calling_process->null_object();
  Process* subject_process = group->lookup(process_id);
  if (subject_process == null) return calling_process->null_object();  // Process not found.
  // Another process's heap is read only while no thread runs or collects
  // it: a collector suspends an idle or scheduled process under this lock
  // (gc_suspend_process), and a process runs only after run_process set it to
  // running under this lock. Otherwise the numbers are those the process
  // published before, and it publishes new ones when it next stops running
  // (run_process). Reading a process that was scavenging crashed a device
  // (its new space had no chunk for a moment).
  Process::State state = subject_process->state();
  if (subject_process == calling_process || state == Process::IDLE || state == Process::SCHEDULED) {
    subject_process->publish_heap_stats();
  } else {
    subject_process->request_heap_stats();
  }
  const Process::HeapStats& heap = subject_process->heap_stats();
  uword length = array->length();
#ifdef TOIT_ESP32
  multi_heap_info_t info;
  heap_caps_get_info(&info, MALLOC_CAP_8BIT);
#else
  struct multi_heap_info_t {
      uword total_free_bytes;
      uword largest_free_block;
  } info;
  info.total_free_bytes = Smi::MAX_SMI_VALUE;
  info.largest_free_block = Smi::MAX_SMI_VALUE;
#endif
  uword max = Smi::MAX_SMI_VALUE;
  switch (length) {
    default:
    case 11:
      array->at_put(10, Smi::from(heap.full_compacting_gc_count));
      [[fallthrough]];
    case 10:
      array->at_put(9, Smi::from(heap.full_gc_count));
      [[fallthrough]];
    case 9:
      array->at_put(8, Smi::from(Utils::min(max, info.largest_free_block)));
      [[fallthrough]];
    case 8:
      array->at_put(7, Smi::from(Utils::min(max, info.total_free_bytes)));
      [[fallthrough]];
    case 7:
      array->at_put(6, Smi::from(process_id));
      [[fallthrough]];
    case 6:
      array->at_put(5, Smi::from(group_id));
      [[fallthrough]];
    case 5: {
      Object* total = Primitive::integer(heap.total_bytes_allocated, calling_process);
      if (Primitive::is_error(total)) return total;
      array->at_put(4, total);
    }
      [[fallthrough]];
    case 4:
      array->at_put(3, Smi::from(subject_process->message_count()));
      [[fallthrough]];
    case 3:
      array->at_put(2, Smi::from(heap.bytes_reserved));
      [[fallthrough]];
    case 2:
      array->at_put(1, Smi::from(heap.bytes_allocated));
      [[fallthrough]];
    case 1:
      array->at_put(0, Smi::from(heap.gc_count));
      [[fallthrough]];
    case 0:
      (void)0;  // Do nothing.
  }
  return array;
}

void Scheduler::run_process(Locker& locker, Process* process, SchedulerThread* scheduler_thread) {
  wait_for_any_gc_to_complete(locker, process, Process::RUNNING);
  // While we waited, another process may have ended the execution. It only
  // stopped the processes that were running.
  if (has_exit_reason()) return;
  process->set_scheduler_thread(scheduler_thread);
  process->set_run_timestamp(OS::get_monotonic_time());

  ProcessRunner* runner = process->runner();
  bool interpreted = (runner == null);
  Interpreter::Result result(Interpreter::Result::PREEMPTED);
  uint8* preemption_method_header_bcp = null;
  if (interpreted) {
    if (process->profiler() && process->profiler()->is_active()) {
      notify_profiler(locker, 1);
    }

    Interpreter* interpreter = scheduler_thread->interpreter();
    interpreter->activate(process);
    process->set_idle_since_gc(false);
    if (process->signals() == 0) {
      Unlocker unlock(locker);
      result = interpreter->run();
    }
    preemption_method_header_bcp = interpreter->preemption_method_header_bcp();
    interpreter->deactivate();
    // The collecting thread can't continue before this thread releases the lock.
    // At that point the process waits in [wait_for_any_gc_to_complete], or the
    // system is shutting down.
    stop_awaiting_thread(locker, scheduler_thread);

    if (process->profiler() && process->profiler()->is_active()) {
      notify_profiler(locker, -1);
    }
  } else if (process->signals() == 0) {
    ASSERT(process->idle_since_gc());
    Unlocker unlock(locker);
    result = runner->run();
  }

  process->clear_run_timestamp();
  process->set_scheduler_thread(null);
  // For process_stats, if it asked while the process ran: the process's
  // heap as it stopped (it still counts as running, and this thread holds
  // the lock).
  if (process->heap_stats_requested()) process->publish_heap_stats();

  while (result.state() != Interpreter::Result::TERMINATED) {
    uint32 signals = process->signals();
    if (signals == 0) break;
    if (signals & Process::KILL) {
      result = Interpreter::Result(Interpreter::Result::TERMINATED);
      // TODO(kasper): Would it be meaningful to clear the KILL
      // signal bits here like the other cases?
    } else if (signals & Process::PREEMPT) {
      // The process may just have asked for a deep sleep or a reset. It doesn't
      // ask again.
      if (result.state() == Interpreter::Result::YIELDED) {
        result = Interpreter::Result(Interpreter::Result::PREEMPTED);
      }
      process->clear_signal(Process::PREEMPT);
    } else {
      UNREACHABLE();
    }
  }

  switch (result.state()) {
    case Interpreter::Result::PREEMPTED: {
      Profiler* profiler = process->profiler();
      Task* task = process->task();
      if (profiler && task && profiler->should_profile_task(task->id())) {
        Stack* stack = task->stack();
        if (stack) {
          ASSERT(preemption_method_header_bcp);
          if (preemption_method_header_bcp) {
            Program* program = process->program();
            int method = Interpreter::method_bci(program, preemption_method_header_bcp);
            int bci = stack->absolute_bci_at_preemption(program, method);
            if (bci >= 0) {
              profiler->register_method(method);
              profiler->increment(bci);
            }
          }
        }
      }
      wait_for_any_gc_to_complete(locker, process, Process::IDLE);
      process_ready(locker, process);
      break;
    }

    case Interpreter::Result::YIELDED:
      wait_for_any_gc_to_complete(locker, process, Process::IDLE);
      // An external process may have been killed while we waited.
      if (process->has_messages() || process->signals() != 0) {
        process_ready(locker, process);
      }
      break;

    case Interpreter::Result::TERMINATED: {
      wait_for_any_gc_to_complete(locker, process, Process::RUNNING);

      int id = process->id();
      ProcessGroup* group = process->group();
      bool last_in_group = !group->remove(process);
      ASSERT(group->lookup(id) == null);
      SystemMessage* message = process->take_termination_message(result.value());
      // Nothing may be sent to the boot process once it is being deleted, so
      // we clear boot_process_ before we unlock. Until its termination message
      // has been sent below, the termination messages of other processes (for
      // example the ones it killed on its way out) must not decide the exit
      // state.
      bool is_boot_process = process == boot_process_;
      if (is_boot_process) {
        boot_process_ = null;
        boot_process_exiting_ = true;
      }

      // Deleting processes might need to take the event source lock, so we have
      // to unlock the scheduler to not get into a deadlock with the delivery of
      // an asynchronous event that needs to call [process_ready] and thus also
      // take the scheduler lock.
      { Unlocker unlock(locker);
        delete process;
      }

      num_processes_--;
      if (is_boot_process) boot_process_exiting_ = false;

      // Send the termination message after having deleted the process. This ensures
      // that the message for the boot process will not be assumed to be handled by
      // the boot process that is going away.
      if (!interpreted && boot_process_ == null) {
        // Without a boot process the message would end the execution. An
        // external process can end before the boot process has started.
        delete message;
      } else if (send_system_message(locker, message) != MESSAGE_OK) {
#ifdef TOIT_EMBEDDED
        printf("[message: cannot send termination message for pid %d]\n", id);
#endif
        delete message;
      }

      if (last_in_group) {
        group->unlink();
        delete group;
      }
      break;
    }

    case Interpreter::Result::DEEP_SLEEP: {
      // A garbage collection may be waiting for this process to stop.
      wait_for_any_gc_to_complete(locker, process, Process::RUNNING);
      ExitState exit(EXIT_DEEP_SLEEP, result.value());
      terminate_execution(locker, exit);
      break;
    }

    case Interpreter::Result::RESET: {
      wait_for_any_gc_to_complete(locker, process, Process::RUNNING);
      ExitState exit(EXIT_RESET);
      terminate_execution(locker, exit);
      break;
    }
  }
}

int Scheduler::boot_process_id() {
  Locker locker(mutex_);
  return boot_process_ ? boot_process_->id() : INVALID_PROCESS_ID;
}

int Scheduler::get_priority(int pid) {
  Locker locker(mutex_);
  Process* process = find_process(locker, pid);
  return process ? process->priority() : -1;
}

bool Scheduler::set_priority(int pid, uint8 priority) {
  Locker locker(mutex_);
  Process* process = find_process(locker, pid);
  if (!process) return false;
  update_priority(locker, process, priority);
  return true;
}

void Scheduler::update_priority(Locker& locker, Process* process, uint8 priority) {
  process->set_target_priority(priority);
  if (process->state() == Process::RUNNING) {
    process->signal(Process::PREEMPT);
  } else if (process->state() == Process::SCHEDULED) {
    ready_queue(process->priority()).remove(process);
    ready_count_--;
    process->set_state(Process::IDLE);
    process_ready(locker, process);
  }
}

bool Scheduler::claim_gc_target(Locker& locker, Process* target, bool doing_cross_process_gc) {
  if (target->program() == null) return false;  // External process.
  if (target->idle_since_gc()) return false;
  // Only one thread at a time does a cross-process GC, and the waiting processes
  // stay suspended until it is done. Any other thread must leave them alone.
  if (target->state() == Process::SUSPENDED_AWAITING_GC) return doing_cross_process_gc;
  // A running process can't be collected, and a suspended one already belongs
  // to a GC on another thread.
  if (target->state() != Process::IDLE && target->state() != Process::SCHEDULED) return false;
  gc_suspend_process(locker, target);
  return true;
}

void Scheduler::gc_suspend_process(Locker& locker, Process* process) {
  ASSERT(process->state() != Process::RUNNING);  // Preempt the process first.
  ASSERT(process->state() != Process::SUSPENDED_AWAITING_GC);
  ASSERT(!process->is_suspended());
  if (process->state() == Process::IDLE) {
    process->set_state(Process::SUSPENDED_IDLE);
  } else if (process->state() == Process::SCHEDULED) {
    process->set_state(Process::SUSPENDED_SCHEDULED);
    ready_queue(process->priority()).remove(process);
    ready_count_--;
  }
  ASSERT(process->is_suspended());
}

void Scheduler::gc_resume_process(Locker& locker, Process* process) {
  ASSERT(process->state() != Process::SUSPENDED_AWAITING_GC);
  ASSERT(process->is_suspended());
  bool was_scheduled = process->state() == Process::SUSPENDED_SCHEDULED;
  process->set_state(Process::IDLE);
  if (was_scheduled) process_ready(locker, process);
  ASSERT(!process->is_suspended());
}

void Scheduler::wait_for_any_gc_to_complete(Locker& locker, Process* process, Process::State new_state) {
  ASSERT(process->scheduler_thread() == null);
  if (gc_cross_processes_) {
    process->set_state(Process::SUSPENDED_AWAITING_GC);
    do {
      OS::wait(gc_condition_);
    } while (gc_cross_processes_);
  }
  process->set_state(new_state);
}

void Scheduler::stop_awaiting_thread(Locker& locker, SchedulerThread* thread) {
  USE(locker);  // We assume we own the mutex here.
  if (!thread->is_awaited_by_gc()) return;
  thread->set_awaited_by_gc(false);
  if (--gc_waiting_for_preemption_ == 0) OS::signal_all(gc_condition_);
}

void Scheduler::wait_for_other_cross_process_gc(Locker& locker, uint32 finished) {
  // Only wait for the GC that was active when we entered gc(). If it already
  // finished while we collected our own process (even if a newer GC has since
  // started), return immediately instead of waiting on the newer GC.
  while (cross_process_gcs_finished_ == finished) {
    OS::wait(gc_condition_);
  }
}

SchedulerThread* Scheduler::start_thread(Locker& locker) {
  if (num_threads_ == max_threads_) return null;
  // On FreeRTOS we start both threads at boot time and then don't start
  // other threads. This should be enough, and should ensure that allocation
  // does not fail. On other platforms we assume that allocation will
  // not fail.
  SchedulerThread* new_thread = _new SchedulerThread(this);
  if (new_thread == null) FATAL("OS thread spawn failed");
  int core = num_threads_++;
  threads_.prepend(new_thread);
  // TODO(kasper): Try to get back to only using 4KB for the stacks. We
  // bumped the limit to support SD card mounting on ESP32.
  if (!new_thread->spawn(8 * KB, core)) FATAL("OS thread spawn failed");
  return new_thread;
}

void Scheduler::process_ready(Process* process) {
  Locker locker(mutex_);
  process_ready(locker, process);
}

void Scheduler::process_ready(Locker& locker, Process* process) {
  USE(locker);  // We assume we own the mutex here.

  // No process runs anymore. Resources still have events while we delete the
  // processes, and must not start new threads or leave deleted processes in
  // the ready queues.
  if (has_exit_reason()) return;

  Process::State state = process->state();
  if (state != Process::IDLE) {
    if (state == Process::SUSPENDED_IDLE) {
      process->set_state(Process::SUSPENDED_SCHEDULED);
    }
    return;
  }
  process->set_state(Process::SCHEDULED);

  uint8 priority = process->update_priority();
  ready_queue(priority).append(process);
  if (++ready_count_ == 1) {
    // Only signal if we added the first ready process.
    OS::signal(has_processes_);
  }

  // Count the number of idle scheduler threads.
  int idle = 0;
  for (SchedulerThread* thread : threads_) {
    Process* process = thread->interpreter()->process();
    if (process) continue;
    if (++idle >= ready_count_) return;
  }

  // On some platforms, we can dynamically spin up another thread
  // to take care of the extra work.
  SchedulerThread* extra_thread = start_thread(locker);
  if (extra_thread) return;

  // TODO(kasper): Can we avoid preempting anything? If we know
  // that there are already enough processes marked for preemption
  // to satisfy all the more important ready processes, we don't
  // need more.

  // If all scheduler threads are busy running code, we preempt
  // the lowest priority process unless it is more important
  // than the process we're enqueuing.
  Process* lowest = null;
  uint8 lowest_priority = 0;
  for (SchedulerThread* thread : threads_) {
    // If the thread has already been picked to be preempted,
    // we choose another one.
    Process* process = thread->interpreter()->process();
    if (process == null || (process->signals() & Process::PREEMPT) != 0) continue;
    // If a process is external we cannot preempt it.
    if (process->program() == null) continue;
    // If we already have a better candidate, we skip this one.
    if (lowest && process->priority() >= lowest_priority) continue;
    lowest = process;
    lowest_priority = process->priority();
  }

  if (lowest && lowest_priority < priority) {
    lowest->signal(Process::PREEMPT);
  }
}

void Scheduler::terminate_execution(Locker& locker, ExitState exit) {
  if (!has_exit_reason()) {
    exit_state_ = exit;
  }

  for (SchedulerThread* thread : threads_) {
    Process* process = thread->interpreter()->process();
    if (process != null) {
      process->signal(Process::KILL);
    }
  }

  OS::signal(has_processes_);
  OS::signal_all(gc_condition_);
}

void Scheduler::tick(Locker& locker, int64 now) {
  // A healthy CPU-bound process need not return to the scheduler. The tick
  // thread must keep platform watchdogs alive in that case as well.
  OS::feed_watchdog();
  tick_schedule(locker, now, true);

  int first_non_empty_ready_queue = NUMBER_OF_READY_QUEUES;
  for (int i = 0; i < NUMBER_OF_READY_QUEUES; i++) {
    if (ready_queue_[i].is_empty()) continue;
    first_non_empty_ready_queue = i;
    break;
  }

  bool any_profiling = num_profiled_processes_ > 0;
  bool any_ready = first_non_empty_ready_queue < NUMBER_OF_READY_QUEUES;
  if (!PROCESS_MAX_RUN_TIME_ENFORCE && !any_profiling && !any_ready) return;

  for (SchedulerThread* thread : threads_) {
    Process* process = thread->interpreter()->process();
    if (process == null) continue;

    int64 run_time_us = process->run_time_us(now);
    if (PROCESS_MAX_RUN_TIME_ENFORCE && run_time_us > PROCESS_MAX_RUN_TIME_US) {
      fprintf(stderr, "Potential deadlock detected:\n");
      fprintf(stderr, "  Process: %d\n", process->id());
      uint8* current_bcp = process->current_bcp();
      Program* program = process->program();  // External processes have null programs.
      if (program) {
        const uint8* uuid = process->group()->image_id();
        char uuid_buffer[37];
        snprintf(uuid_buffer, sizeof(uuid_buffer), "%08x-%04x-%04x-%04x-%04x%08x",
            static_cast<int>(Utils::read_unaligned_uint32_be(uuid)),
            static_cast<int>(Utils::read_unaligned_uint16_be(uuid + 4)),
            static_cast<int>(Utils::read_unaligned_uint16_be(uuid + 6)),
            static_cast<int>(Utils::read_unaligned_uint16_be(uuid + 8)),
            static_cast<int>(Utils::read_unaligned_uint16_be(uuid + 10)),
            static_cast<int>(Utils::read_unaligned_uint32_be(uuid + 12)));
        fprintf(stderr, "  Program: %s\n", uuid_buffer);

        if (program->is_valid_bcp(current_bcp)) {
          int bci = program->absolute_bci_from_bcp(current_bcp);
          fprintf(stderr, "  BCI: 0x%x\n", bci);

          Opcode opcode = static_cast<Opcode>(*current_bcp);
          if (opcode == Opcode::PRIMITIVE) {
            int module = current_bcp[1];
            int index = Utils::read_unaligned_uint16(current_bcp + 2);
            fprintf(stderr, "  Primitive: %d:%d\n", module, index);
          } else if (opcode == Opcode::ALLOCATE) {
            fprintf(stderr, "  Allocate: %d\n", current_bcp[1]);
          } else if (opcode == Opcode::ALLOCATE_WIDE) {
            fprintf(stderr, "  Allocate: %d\n", Utils::read_unaligned_uint16(current_bcp + 1));
          }
        }
        FATAL("Potential dead-lock");
      }
      FATAL("Potential dead-lock detected in process %d\n", process->id());
    }

    if (process->signals() & Process::PREEMPT) continue;
    bool should_preempt =
         (PROCESS_MAX_RUN_TIME_ENFORCE && run_time_us > PROCESS_MAX_RUN_TIME_US / 2)
      || (any_profiling && process->profiler() != null)
      || (any_ready && compute_ready_queue_index(process->priority()) >= first_non_empty_ready_queue);
    if (should_preempt) process->signal(Process::PREEMPT);
  }
}

void Scheduler::tick_schedule(Locker& locker, int64 now, bool reschedule) {
  int period = (num_profiled_processes_ > 0)
      ? TICK_PERIOD_PROFILING_US
      : TICK_PERIOD_US;
  int64 next = now + period;
  if (!reschedule && next >= tick_next()) return;
  next_tick_ = next;
  if (!reschedule) OS::signal(has_threads_);
}

void Scheduler::notify_profiler(int change) {
  Locker locker(mutex_);
  notify_profiler(locker, change);
}

void Scheduler::notify_profiler(Locker& locker, int change) {
  num_profiled_processes_ += change;
  tick_schedule(locker, OS::get_monotonic_time(), false);
}

Process* Scheduler::find_process(Locker& locker, int pid) {
  for (ProcessGroup* group : groups_) {
    Process* p = group->lookup(pid);
    if (p != null) return p;
  }
  return null;
}

namespace {

struct ProcessChunkWalk {
  void* context;
  Scheduler::ProcessChunkCallback* callback;
  const Scheduler::ProcessChunkOwner* owner;
};

void forward_process_chunk(void* context, Process* process, uword address, uword size) {
  auto walk = static_cast<ProcessChunkWalk*>(context);
  walk->callback(walk->context, walk->owner, address, size);
}

}  // namespace

void Scheduler::iterate_process_chunks(void* context, ProcessChunkCallback* callback) {
  Locker locker(mutex_);
  for (ProcessGroup* group : groups_) {
    ProcessListFromProcessGroup& processes = group->processes();
    for (auto it : processes) {
      Program* program = it->program();
      if (program == null) continue;  // External process.
      // The callback gets a copy of what it may need to know about the
      // process: the process can be deleted once the lock is released.
      ProcessChunkOwner owner;
      owner.pid = it->id();
      owner.is_boot_process = it == boot_process_;
      memcpy(owner.program_id, group->image_id(), UUID_SIZE);
      ProcessChunkWalk walk = { context, callback, &owner };
      it->object_heap()->iterate_chunks(&walk, forward_process_chunk);
    }
  }
}

} // namespace toit
