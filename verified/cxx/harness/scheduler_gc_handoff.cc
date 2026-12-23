// Copyright (C) 2026 Toit contributors.

// The collections handed to a scheduler thread (docs/sandbox-guarantee.md
// 2.8): Scheduler::start_gc_hand_off and continue_gc_hand_off (the steps of
// gc_on_scheduler_thread), serve_gc_request, the scheduler loop's turn
// (Scheduler::run, one iteration of its loop per call, and its tail at
// exit) and terminate_execution, extracted from src/scheduler.cc by run.sh
// (scheduler_gc_handoff_inc), interleaved.
//
// Every field of the protocol (gc_request_pending_, _serving_, _untaken_,
// gc_requests_started_, _finished_, gc_cross_processes_,
// gc_cross_collections_finished_) is read and written only under the
// scheduler lock: in the extracted functions, which run here and whose
// every call of a stub asserts the lock held or released as the stub
// requires (P1), and elsewhere in Scheduler::gc (under its Locker; its
// contract checked by scheduler-gc-scan), collect_idle_for_floor,
// wait_for_any_gc_to_complete and tick (reads under the lock; the review,
// section C, "Mutual exclusion and field discipline";
// verified/cxx/annotated/counter-access.txt lists every writer). So a
// thread's steps between two acquisitions of the lock are atomic, and the
// interleavings that matter are those of the critical sections. Each actor
// is a state machine whose steps call the real code under the lock:
//   requesters (1 or 2; threads that are no scheduler thread, or a
//     scheduler thread): their first step (start_gc_hand_off) and one step
//     per wake-up (continue_gc_hand_off); gc_on_scheduler_thread's glue,
//     the wait loop between them, is pinned by run.sh's extraction;
//   scheduler threads (0, 1 or 2): a step is a thread coming back to its
//     loop (from its idle wait, from a process it runs (preempted, or its
//     slice ended), from a primitive (which ignores preemption)) and one
//     turn of the loop, in one critical section as in the VM;
//   the served collection (gc(), stubbed by its contract, which
//     scheduler-gc-scan checks on the real gc()): it takes the barrier or
//     finds it taken, returns whether it held it; it releases it, counts
//     the collection and signals gc_condition_ under the lock. The serving
//     thread waits for it (and then, when its gc() collected nothing, for
//     the collection holding the barrier) with the other actors' steps
//     running meanwhile;
//   a third party that takes and releases the barrier at any step (an
//     interpreter's collection that tries hard, on another thread), or
//     holds it from the start;
//   the exit: terminate_execution, or the exit reason set without signals
//     (launch_program's EXIT_DONE);
//   time: a step of 1 us or GC_HAND_OFF_TAKE_US, and a waiter woken at its
//     deadline moves the clock there (other waiters may wake late).
// Condition variables are modelled precisely: a waiter returns after a
// signal sent while it waited, at its deadline, or on a counted spurious
// wake-up (at most one per run: more are equivalent, since the requesters'
// deadlines are absolute from their call and continue_gc_hand_off changes
// nothing until it gives up, and the serve's and the idle wait re-check
// their conditions; the ESP32's condition variable has none), so a missing
// signal is seen. The counters
// start anywhere in their 32-bit range (wrap-around included); the clock
// is a constant (a symbolic one multiplies the solver's time by ten; the
// protocol only compares times with each other).
//
// The properties (assertion prefixes; the review's invariants,
// opentoit-sandbox-artifacts/review-gc-handoff, section D):
//   P1  the lock: every step takes and releases it once, every stub runs
//       as the lock state requires, the served collection runs unlocked;
//   I2  at most one requested collection at a time: started - finished is
//       1 exactly while one is served, and no turn serves during a serve;
//   I3  an untaken request's ticket is started + 1, a taken one's started
//       (being served), a served one's has finished;
//   I4  pending == (untaken > 0), untaken = the requesters waiting untaken;
//   I6  while a request is pending and unserved, a scheduler thread is on
//       its way back to the loop (on top of it, signalled, preempted, or in
//       a primitive that returns), and none goes idle;
//   P5  true only after a collection that started after the request
//       finished (a ghost count of barrier takes), or, for a call that
//       found the barrier held, after that collection finished; a call
//       waits for the barrier's holder exactly when there is one;
//   B3  such a call doesn't wait on once that collection has finished; the
//       serving thread doesn't wait once a collection released the barrier
//       since its serve began;
//   P7  wait bounds: GC_HAND_OFF_TOTAL_US from the call, TAKE_US while
//       untaken; a give-up only at the deadline or at exit;
//   G   a requester whose collection finished doesn't give up;
//   L   no lost wake-up: a requester woken only by its deadline finds its
//       collection unfinished; the serving thread waits only while a
//       collection holds the barrier (every release signals, so its wait
//       ends);
//   E   at exit (terminate_execution, a thread leaving its loop) a waiting
//       requester is signalled, and no requester waits again once the VM
//       exits;
//   P9  in place only on a scheduler thread, or (hosts) before the first
//       one starts; at exit a thread that is no scheduler thread gets no
//       collection;
//   U   a serve takes at least one waiting request (no unrequested
//       collection);
//   P8  the serving thread runs no process.
// Not expressible here: the review's invariant 5 (no lock a requester
// holds is taken in the collection: a property of the call graph, plan
// DEVICE-GEN.md 59 (2)), 7 and 8 as stated about real time (the clock is
// a model; the bounds are P7 over it), and liveness beyond the bounds:
// every requester returns is checked as "it returns at its deadline at the
// latest" (P7 with the precise waits), not as termination of the VM.

#include "prelude.h"
#ifdef CXXV_ESP32_CONFIG
#include "device_esp32.h"
#endif
#define private public
#define protected public
#include "process.cc"
#undef protected
#undef private
#include "hw_perf.h"

namespace toit {
// The scheduler loop of the world's steps: the same loop (run.sh extracts
// Scheduler::run a second time, as InnerScheduler::run), whose
// serve_gc_request is the harness's. Serves run only in the serve slots
// (Scheduler::run, the real serve_gc_request): between two slots, a turn
// that would serve is left to the next slot (the steps before it can be
// any number up to the bound, so a serve can start at any point); inside a
// serve, a turn that would serve is a second serve at once (I2). So steps
// nest at most one serve deep, and the model has no recursion.
struct InnerScheduler : public Scheduler {
  void run(SchedulerThread* scheduler_thread);
  void serve_gc_request(Locker& locker);
};
// InnerScheduler::run's idle wait (run.sh renames its OS::wait call): the
// world's steps never reach OS::wait, which runs steps itself.
void cxxv_idle_wait(ConditionVariable* cv);
#include "scheduler_gc_handoff.inc"
}

using namespace toit;

// The hand-off's statistics: static members, defined in scheduler.cc.
uint32 Scheduler::gc_hand_off_give_ups_under_way_ = 0;
uint32 Scheduler::gc_hand_off_give_ups_untaken_ = 0;
uint32 Scheduler::gc_hand_off_give_ups_taken_ = 0;
uint32 Scheduler::gc_preemption_timeouts_ = 0;

#ifndef CXXV_HANDOFF_STEPS
#define CXXV_HANDOFF_STEPS 10
#endif
// Time steps between the other steps (0: time passes only when a waiter
// wakes by its deadline).
#ifndef CXXV_HANDOFF_CLOCK
#define CXXV_HANDOFF_CLOCK 1
#endif
#ifndef CXXV_HANDOFF_NOW
#define CXXV_HANDOFF_NOW 1000000
#endif
#ifndef CXXV_HANDOFF_SERVES
#define CXXV_HANDOFF_SERVES 2
#endif
#ifndef CXXV_HANDOFF_INNER
#define CXXV_HANDOFF_INNER 6
#endif

extern InnerScheduler scheduler;
extern Mutex scheduler_mutex;
extern ConditionVariable has_processes, has_threads, gc_condition;
extern SchedulerThread thread_0, thread_1;
extern Process process_0, process_1;
extern VM vm;
VM* VM::current_ = &vm;

// The scheduler threads (a job per count: 0, hosts before the first one
// starts; 1, the ESP32-C6; 2, the classic ESP32 and hosts).
#ifndef CXXV_HANDOFF_THREADS
#define CXXV_HANDOFF_THREADS 2
#endif
static const int THREADS = CXXV_HANDOFF_THREADS;
static const int MODELLED_THREADS = 2;
static const int REQUESTERS = 2;
static SchedulerThread* const threads[MODELLED_THREADS] = { &thread_0, &thread_1 };
static Process* const processes[MODELLED_THREADS] = { &process_0, &process_1 };

enum ThreadPhase { T_ABSENT, T_TOP, T_IDLE, T_RUNNING, T_PRIMITIVE, T_SERVING, T_EXITED };
struct ThreadModel {
  ThreadPhase phase;
  bool signalled;  // Idle: has_processes_ was signalled since it waits.
  bool preempted;  // Running: its process was asked to stop.
};
static ThreadModel tm[MODELLED_THREADS];

enum RequesterPhase { R_ABSENT, R_NEW, R_WAITING, R_DONE };
struct RequesterModel {
  RequesterPhase phase;
  bool on_scheduler_thread;
  Scheduler::GcHandOff hand_off;
  int64 deadline;    // Of the current wait.
  bool signalled;    // gc_condition_ was signalled since the wait began.
  bool exit_woken;   // During the wait: terminate_execution, or a scheduler thread left its loop.
  // Ghost state.
  uint32 takes_at_post;      // Barrier takes before the call.
  uint32 holder_at_entry;    // For a call that found a collection under way: its take number.
  bool collected_after_post; // A collection taken after the call has released the barrier.
  bool under_way_finished;   // The collection under way at the call has released it.
  bool taken;                // A serve took the request.
  uint32 served_by;          // That serve's number.
  bool served_done;          // That serve has finished.
};
static RequesterModel rm[REQUESTERS];
static char requester_threads[REQUESTERS];

static Thread* current_thread;
Thread* Thread::current() { return current_thread; }

static bool held;        // The scheduler lock.
static int64 now;
static unsigned budget;   // World steps left.
static unsigned spurious; // Spurious wake-ups left.
static int turn_thread = -1;
static bool tail_ran;

// The barrier's ghost: takes counts them; holder is the take number of the
// collection that holds it (0: none).
static uint32 takes, holder;
static bool third_party_holds;
// The served collection (gc() of serve_gc_request).
enum CollectionPhase { G_OFF, G_PRE, G_HOLD, G_DONE };
static CollectionPhase g = G_OFF;
static bool g_took;
static uint32 serves_begun, serves_done;
// The serving thread waits on gc_condition_ for the collection holding the barrier.
static bool serve_waiting, serve_signalled;
// A barrier release since the serve began (its gc() was called).
static bool serve_released;
static unsigned serve_waits;
// Inside a serve (its collection, or its wait for the barrier): the steps
// run there can't serve (InnerScheduler) and never nest deeper.
static int depth;

static void world_step();
static void served_collection_step();
static void check_invariants();

void Locker::enter() {
  CXXV_ASSERT(this->mutex() == &scheduler_mutex && !held, "P1: the scheduler lock is taken by one thread at a time");
  held = true;
}

void Locker::leave() {
  CXXV_ASSERT(this->mutex() == &scheduler_mutex && held, "P1: the scheduler lock is released by its holder");
  held = false;
}

int64 OS::get_monotonic_time() {
  CXXV_ASSERT(held, "P1: the hand-off reads the clock under the scheduler lock");
  return now;
}

void OS::feed_watchdog() {
  CXXV_ASSERT(held, "P1: the loop turn runs under the scheduler lock");
}

void Interpreter::preempt() {
  CXXV_ASSERT(held, "P1: processes are signalled under the scheduler lock");
  if (this == threads[0]->interpreter()) tm[0].preempted = true;
  if (this == threads[1]->interpreter()) tm[1].preempted = true;
}

// A barrier release: the requests waiting for a collection see it.
static void ghost_release(uint32 take) {
  if (tm[0].phase == T_SERVING || tm[1].phase == T_SERVING) serve_released = true;
  for (int r = 0; r < REQUESTERS; r++) {
    RequesterModel& m = rm[r];
    if (m.phase != R_WAITING) continue;
    if (!m.hand_off.cross && take > m.takes_at_post) m.collected_after_post = true;
    if (m.hand_off.cross && take == m.holder_at_entry) m.under_way_finished = true;
  }
}

static uint32 ghost_take() {
  takes++;
  holder = takes;
  return takes;
}

static bool idle_unsignalled(int t) {
  return tm[t].phase == T_IDLE && !tm[t].signalled;
}

void OS::signal(ConditionVariable* cv) {
  CXXV_ASSERT(held, "P1: condition variables are signalled under the scheduler lock");
  if (cv == &has_threads) {
    // Only the loop's tail signals has_threads_: the thread left its loop.
    tail_ran = true;
    return;
  }
  CXXV_ASSERT(cv == &has_processes, "model: signal only has_processes_ and has_threads_");
  // One waiter wakes, if there is one.
  bool first = THREADS > 0 && idle_unsignalled(0);
  bool second = THREADS > 1 && idle_unsignalled(1);
  if (first && (!second || nondet_bool())) {
    tm[0].signalled = true;
  } else if (second) {
    tm[1].signalled = true;
  }
}

void OS::signal_all(ConditionVariable* cv) {
  CXXV_ASSERT(held, "P1: condition variables are signalled under the scheduler lock");
  if (cv == &has_processes) {
    for (int t = 0; t < THREADS; t++) {
      if (tm[t].phase == T_IDLE) tm[t].signalled = true;
    }
    return;
  }
  CXXV_ASSERT(cv == &gc_condition, "model: signal_all only has_processes_ and gc_condition_");
  for (int r = 0; r < REQUESTERS; r++) {
    if (rm[r].phase == R_WAITING) rm[r].signalled = true;
  }
  if (serve_waiting) serve_signalled = true;
}

bool OS::wait_us(ConditionVariable* cv, int64 us) {
  CXXV_ASSERT(false, "model: the extracted steps never wait themselves");
  return false;
}

static bool pending_unserved() {
  return scheduler.gc_request_pending_ && !scheduler.gc_request_serving_ && !scheduler.has_exit_reason();
}

// The scheduler loop's idle wait: the thread is idle until signalled; its
// turn ends here (the loop continues with the next turn).
void toit::cxxv_idle_wait(ConditionVariable* cv) {
  CXXV_ASSERT(held && turn_thread >= 0 && cv == &has_processes, "P1: a scheduler thread waits holding the scheduler lock");
  CXXV_ASSERT(!pending_unserved(), "I6: no scheduler thread goes idle while a request waits unserved");
  tm[turn_thread].phase = T_IDLE;
  tm[turn_thread].signalled = false;
}

void OS::wait(ConditionVariable* cv) {
  if (cv == &has_processes) {
    cxxv_idle_wait(cv);
    return;
  }
  CXXV_ASSERT(held && turn_thread >= 0, "P1: a scheduler thread waits holding the scheduler lock");
  int t = turn_thread;
  if (depth > 0) {
    CXXV_ASSERT(false, "I2: one requested collection at a time");
    CXXV_ASSUME(false);
    return;
  }
  CXXV_ASSERT(cv == &gc_condition && tm[t].phase == T_SERVING,
              "model: only the serving thread waits on gc_condition_ in the loop");
  // The wait returns at most three times before the collection holding the
  // barrier finishes (a spurious wake-up; terminate_execution's and a
  // leaving thread's signals): a bound for the model checker's unwinding of
  // serve_gc_request's loop.
  CXXV_ASSUME(serve_waits++ < 3);
  // Every release of the barrier signals gc_condition_: a wait while it is
  // free could last until some later collection of every process.
  CXXV_ASSERT(scheduler.gc_cross_processes_, "L: the serving thread waits only while a collection holds the barrier");
  // A collection that held the barrier since the serve began started after
  // the requests it serves: once one has finished, the serve is done.
  CXXV_ASSERT(!serve_released, "B3: the serving thread doesn't wait once a collection released the barrier since its serve began");
  held = false;
  serve_waiting = true;
  serve_signalled = false;
  unsigned steps = 0;
  depth++;
  // Until a signal (or a spurious wake-up); the other actors may run
  // after it too, before this thread has the lock again.
  while (true) {
    if (serve_signalled && nondet_bool()) break;
    if (!serve_signalled && spurious > 0 && nondet_bool()) {
      spurious--;
      break;
    }
    CXXV_ASSUME(steps++ < CXXV_HANDOFF_INNER);
    world_step();
  }
  depth--;
  serve_waiting = false;
  turn_thread = t;
  current_thread = threads[t];
  held = true;
}

Process* Scheduler::dequeue_ready_process() {
  CXXV_ASSERT(held && ready_count_ > 0 && turn_thread >= 0, "P1: dequeue a ready process under the lock");
  ready_count_--;
  Process* process = processes[turn_thread];
  process->set_state(Process::SCHEDULED);
  return process;
}

void Scheduler::run_process(Locker& locker, Process* process, SchedulerThread* scheduler_thread) {
  int t = turn_thread;
  CXXV_ASSERT(held && scheduler_thread == threads[t] && process == processes[t],
              "model: run the dequeued process on the turn's thread");
  // The process runs (its turn ends here); it comes back by a later step.
  // It runs bytecode (it stops when asked) or is inside a primitive (it
  // doesn't).
  tm[t].phase = nondet_bool() ? T_RUNNING : T_PRIMITIVE;
  tm[t].preempted = false;
  scheduler_thread->interpreter()->process_ = process;
  process->scheduler_thread_ = scheduler_thread;
  process->signals_ = 0;
}

// The served collection: gc(null, true, true) on the serving thread, by
// its contract (scheduler-gc-scan checks it on the real gc()): it takes the
// barrier if it is free, and later releases it, counts the collection and
// signals gc_condition_, under the lock each time; it returns whether it
// held the barrier. Meanwhile (the lock released) the other actors run.
bool Scheduler::gc(Process* process, bool malloc_failed, bool try_hard) {
  int t = turn_thread;
  CXXV_ASSERT(!held && process == nullptr && malloc_failed && try_hard && t >= 0,
              "P1: the served collection is gc(null, true, true), without the scheduler lock");
  if (depth > 0 || g != G_OFF) {
    CXXV_ASSERT(false, "I2: one requested collection at a time");
    CXXV_ASSUME(false);
    return false;
  }
  CXXV_ASSERT(threads[t]->interpreter()->process() == nullptr,
              "P8: the serving thread runs no process");
  // The serve took every request that waited untaken: each now waits for
  // this collection (ticket == started).
  int served = 0;
  serves_begun++;
  for (int r = 0; r < REQUESTERS; r++) {
    RequesterModel& m = rm[r];
    if (m.phase != R_WAITING || m.hand_off.cross || m.taken) continue;
    if (m.hand_off.ticket != scheduler.gc_requests_started_) continue;
    m.taken = true;
    m.served_by = serves_begun;
    served++;
  }
  CXXV_ASSERT(served > 0, "U: a scheduler thread serves only a collection that a waiting thread requested");
  serve_waits = 0;
  serve_released = false;
  tm[t].phase = T_SERVING;
  g = G_PRE;
  unsigned steps = 0;
  depth++;
  // gc() takes the lock and looks at the barrier at once (no step of the
  // others before), or after some steps (a world step of the collection).
  if (nondet_bool()) {
    served_collection_step();
    check_invariants();
  }
  // Until the collection is done; the other actors may run after it
  // too (gc() releases its lock, then the serve takes it again).
  while (true) {
    if (g == G_DONE && nondet_bool()) break;
    CXXV_ASSUME(steps++ < CXXV_HANDOFF_INNER);
    world_step();
  }
  depth--;
  g = G_OFF;
  turn_thread = t;
  current_thread = threads[t];
  return g_took;
}

// A serve inside a serve (the loop's branch that serves a request fires
// while one is being served).
void InnerScheduler::serve_gc_request(Locker& locker) {
  if (depth > 0) CXXV_ASSERT(false, "I2: one requested collection at a time");
  CXXV_ASSUME(false);
}

static void check_invariants() {
  CXXV_ASSERT(!held, "P1: every step releases the scheduler lock");
  uint32 started = scheduler.gc_requests_started_;
  uint32 finished = scheduler.gc_requests_finished_;
  bool serving = scheduler.gc_request_serving_;
  bool some_serving = false;
  for (int t = 0; t < THREADS; t++) {
    if (tm[t].phase == T_SERVING) some_serving = true;
  }
  CXXV_ASSERT(started - finished == (serving ? 1u : 0u) && serving == some_serving,
              "I2: a requested collection is being served exactly when one was started and has not finished");
  int untaken = 0;
  for (int r = 0; r < REQUESTERS; r++) {
    RequesterModel& m = rm[r];
    if (m.phase != R_WAITING || m.hand_off.cross) continue;
    uint32 ticket = m.hand_off.ticket;
    if (!m.taken) {
      untaken++;
      CXXV_ASSERT(ticket == started + 1, "I3: an untaken request waits for the next collection to start");
    } else if (!m.served_done) {
      CXXV_ASSERT(ticket == started && serving, "I3: a taken request waits for the collection being served");
    } else {
      CXXV_ASSERT(static_cast<int32>(finished - ticket) >= 0, "I3: a served request's collection has finished");
    }
  }
  CXXV_ASSERT(scheduler.gc_request_untaken_ == untaken && scheduler.gc_request_pending_ == (untaken > 0),
              "I4: a request is pending exactly while a thread waits for it untaken");
  if (pending_unserved()) {
    bool responsive = false;
    for (int t = 0; t < THREADS; t++) {
      ThreadModel& m = tm[t];
      if (m.phase == T_TOP || m.phase == T_PRIMITIVE || (m.phase == T_IDLE && m.signalled) ||
          (m.phase == T_RUNNING && m.preempted)) {
        responsive = true;
      }
    }
    CXXV_ASSERT(responsive, "I6: a pending request has a scheduler thread on its way back to the loop");
  }
}

static void handle(int r, Scheduler::GcHandOffStep step, int64 wait_us, bool by_deadline) {
  RequesterModel& m = rm[r];
  Scheduler::GcHandOff& h = m.hand_off;
  switch (step) {
    case Scheduler::GC_HAND_OFF_WAIT: {
      CXXV_ASSERT(wait_us > 0 && wait_us <= Scheduler::GC_HAND_OFF_TOTAL_US &&
                  now + wait_us <= h.start + Scheduler::GC_HAND_OFF_TOTAL_US,
                  "P7: a requester waits at most GC_HAND_OFF_TOTAL_US after its call");
      CXXV_ASSERT(h.cross || m.taken || now + wait_us <= h.start + Scheduler::GC_HAND_OFF_TAKE_US,
                  "P7: a request no scheduler thread has taken waits at most GC_HAND_OFF_TAKE_US");
      CXXV_ASSERT(!(h.cross && m.under_way_finished), "B3: a requester returns once the collection under way finished");
      CXXV_ASSERT(!scheduler.has_exit_reason(), "E: a requester doesn't wait again once the VM exits");
      m.deadline = now + wait_us;
      m.signalled = false;
      m.exit_woken = false;
      m.phase = R_WAITING;
      return;
    }
    case Scheduler::GC_HAND_OFF_COLLECTED:
      CXXV_ASSERT(!by_deadline, "L: a requester woken only by its deadline finds no collection finished (no lost wake-up)");
      if (h.cross) {
        CXXV_ASSERT(m.under_way_finished,
                    "P5: a requester that found a collection under way returns true only after that one finished");
      } else {
        CXXV_ASSERT(m.taken && m.served_done && m.collected_after_post,
                    "P5: a requester returns true only after a collection that started after its request finished");
      }
      m.phase = R_DONE;
      return;
    case Scheduler::GC_HAND_OFF_FAILED: {
      bool exit = scheduler.has_exit_reason();
      int64 limit = h.start + ((h.cross || m.taken) ? Scheduler::GC_HAND_OFF_TOTAL_US : Scheduler::GC_HAND_OFF_TAKE_US);
      CXXV_ASSERT(exit || now >= limit, "P7: a requester gives up only at its deadline or at exit");
      CXXV_ASSERT(!m.served_done && !(h.cross && m.under_way_finished),
                  "G: a requester whose collection finished doesn't give up");
      m.phase = R_DONE;
      return;
    }
    default:
      CXXV_ASSERT(false, "P9: only the first step collects in place");
  }
}

static void requester_start(int r) {
  RequesterModel& m = rm[r];
  CXXV_ASSUME(m.phase == R_NEW);
  current_thread = m.on_scheduler_thread ? static_cast<Thread*>(threads[0]) : reinterpret_cast<Thread*>(&requester_threads[r]);
  bool exit = scheduler.has_exit_reason();
  int threads_left = scheduler.num_threads_;
  m.takes_at_post = takes;
  m.holder_at_entry = holder;
  int64 wait_us = 0;
  held = true;
  Scheduler::GcHandOffStep step = scheduler.start_gc_hand_off(current_thread, &m.hand_off, &wait_us);
  CXXV_ASSERT(held, "P1: a step keeps the scheduler lock");
  held = false;
  if (m.on_scheduler_thread) {
    CXXV_ASSERT(step == Scheduler::GC_HAND_OFF_IN_PLACE, "P9: a scheduler thread collects in place");
    m.phase = R_DONE;
    return;
  }
  CXXV_ASSERT(!exit || step == Scheduler::GC_HAND_OFF_FAILED,
              "P9: at exit a thread that is no scheduler thread gets no collection");
  if (step == Scheduler::GC_HAND_OFF_IN_PLACE) {
    CXXV_ASSERT(threads_left == 0 && !exit,
                "P9: a thread that is no scheduler thread collects in place only before the first scheduler thread starts");
    m.phase = R_DONE;
    return;
  }
  if (step == Scheduler::GC_HAND_OFF_FAILED) {
    CXXV_ASSERT(exit, "P7: a requester gives up only at its deadline or at exit");
    m.phase = R_DONE;
    return;
  }
  CXXV_ASSERT(m.hand_off.start == now && m.hand_off.cross == (holder != 0),
              "P5: a call waits for the collection under way exactly when there is one");
  handle(r, step, wait_us, false);
}

static void requester_wake(int r) {
  RequesterModel& m = rm[r];
  CXXV_ASSUME(m.phase == R_WAITING);
  // A wait returns on a signal sent after it began, on a counted spurious
  // wake-up, or at its deadline: time passes then (the other waiters'
  // deadlines may pass too: they wake late).
  bool by_signal = m.signalled;
  bool spurious_wake = false;
  if (!by_signal) {
    if (spurious > 0 && nondet_bool()) {
      spurious--;
      spurious_wake = true;
    } else if (now < m.deadline) {
      now = m.deadline;
    }
  }
  bool by_deadline = !by_signal && !spurious_wake;
  if (by_deadline) {
    CXXV_ASSERT(!m.exit_woken, "E: a requester waiting at exit is woken when the scheduler threads stop serving");
  }
  current_thread = reinterpret_cast<Thread*>(&requester_threads[r]);
  int64 wait_us = 0;
  held = true;
  Scheduler::GcHandOffStep step = scheduler.continue_gc_hand_off(&m.hand_off, &wait_us);
  CXXV_ASSERT(held, "P1: a step keeps the scheduler lock");
  held = false;
  CXXV_ASSERT(step != Scheduler::GC_HAND_OFF_IN_PLACE, "P9: only the first step collects in place");
  handle(r, step, wait_us, by_deadline);
}

static void turn_begin(int t) {
  CXXV_ASSUME(tm[t].phase == T_TOP);
  turn_thread = t;
  current_thread = threads[t];
  tail_ran = false;
}

// After a turn of scheduler thread t: in a serve slot (the loop as it is,
// Scheduler::run), or as a world step (InnerScheduler::run: a turn that
// would serve is left to a slot).
static void turn_end(int t) {
  CXXV_ASSERT(!held, "P1: a turn releases the scheduler lock");
  if (tm[t].phase == T_SERVING) {
    // serve_gc_request returned: its collection is finished.
    serves_done++;
    for (int r = 0; r < REQUESTERS; r++) {
      RequesterModel& m = rm[r];
      if (m.phase == R_WAITING && m.taken && m.served_by == serves_done) m.served_done = true;
    }
    tm[t].phase = T_TOP;
  }
  if (tail_ran) {
    tm[t].phase = T_EXITED;
    for (int r = 0; r < REQUESTERS; r++) {
      if (rm[r].phase == R_WAITING) rm[r].exit_woken = true;
    }
  }
  turn_thread = -1;
}

// A step of scheduler thread t: it comes back to its loop (from its idle
// wait, its process, a primitive) and takes a turn of the loop. In the VM
// both happen in one critical section (the wait and run_process return
// with the scheduler lock taken, and the loop goes on).
static void thread_come_back(int t) {
  ThreadModel& m = tm[t];
  switch (m.phase) {
    case T_TOP:
      break;
    case T_IDLE:
      if (!m.signalled) {
        CXXV_ASSUME(spurious > 0);
        spurious--;
      }
      m.phase = T_TOP;
      break;
    case T_RUNNING:
    case T_PRIMITIVE: {
      // The process stops (preempted, or its time slice or the primitive
      // ended); run_process takes the lock again (the turn below).
      threads[t]->interpreter()->process_ = nullptr;
      processes[t]->scheduler_thread_ = nullptr;
      if (nondet_bool() && scheduler.ready_count_ < 2) scheduler.ready_count_++;
      m.phase = T_TOP;
      break;
    }
    default:
      CXXV_ASSUME(false);
  }
}

static void thread_step(int t) {
  thread_come_back(t);
  turn_begin(t);
  scheduler.InnerScheduler::run(threads[t]);
  turn_end(t);
}

static void third_party_step() {
  Locker locker(&scheduler_mutex);
  if (!third_party_holds) {
    // An interpreter's collection that tries hard takes the barrier, if free.
    CXXV_ASSUME(!scheduler.gc_cross_processes_);
    scheduler.gc_cross_processes_ = true;
    third_party_holds = true;
    ghost_take();
  } else {
    scheduler.gc_cross_processes_ = false;
    scheduler.gc_cross_collections_finished_++;
    OS::signal_all(&gc_condition);
    third_party_holds = false;
    ghost_release(holder);
    holder = 0;
  }
}

static void served_collection_step() {
  Locker locker(&scheduler_mutex);
  if (g == G_PRE) {
    g_took = !scheduler.gc_cross_processes_;
    if (g_took) {
      scheduler.gc_cross_processes_ = true;
      ghost_take();
      g = G_HOLD;
    } else {
      g = G_DONE;
    }
  } else {
    CXXV_ASSUME(g == G_HOLD);
    scheduler.gc_cross_processes_ = false;
    scheduler.gc_cross_collections_finished_++;
    OS::signal_all(&gc_condition);
    ghost_release(holder);
    holder = 0;
    g = G_DONE;
  }
}

static void exit_step() {
  CXXV_ASSUME(!scheduler.has_exit_reason());
  Locker locker(&scheduler_mutex);
  if (nondet_bool()) {
    for (int r = 0; r < REQUESTERS; r++) {
      if (rm[r].phase == R_WAITING) rm[r].exit_woken = true;
    }
    scheduler.terminate_execution(locker, Scheduler::ExitState(Scheduler::EXIT_ERROR));
  } else {
    // launch_program: no process left.
    scheduler.exit_state_.reason = Scheduler::EXIT_DONE;
  }
}

// Time passes between steps (a requester's call comes later than the
// previous step); a deadline passes when its waiter wakes by it.
static void time_step() {
  // A microsecond (the order of two events), or the time a request may
  // wait untaken (two calls with different deadlines).
  now += nondet_bool() ? 1 : Scheduler::GC_HAND_OFF_TAKE_US;
}

static void world_step() {
  CXXV_ASSERT(!held, "P1: every step starts without the scheduler lock");
  CXXV_ASSUME(budget > 0);
  budget--;
  // The actors' indices are constants in each case: the model checker
  // then needs no symbolic index into the models or the threads.
  unsigned choice = nondet_uint();
  switch (choice) {
    case 0:
      requester_start(0);
      break;
    case 1:
      requester_start(1);
      break;
    case 2:
      requester_wake(0);
      break;
    case 7:
      requester_wake(1);
      break;
    case 8:
      CXXV_ASSUME(THREADS > 0 && turn_thread != 0);
      thread_step(0);
      break;
    case 9:
      CXXV_ASSUME(THREADS > 1 && turn_thread != 1);
      thread_step(1);
      break;
    case 3:
      third_party_step();
      break;
    case 4:
      CXXV_ASSUME(g == G_PRE || g == G_HOLD);
      served_collection_step();
      break;
    case 5:
      exit_step();
      break;
    default:
      CXXV_ASSUME(CXXV_HANDOFF_CLOCK && choice == 6);
      time_step();
  }
  check_invariants();
}

// Up to CXXV_HANDOFF_STEPS world steps.
static void steps() {
  for (unsigned i = 0; i < CXXV_HANDOFF_STEPS; i++) {
    if (nondet_bool()) return;
    world_step();
  }
}

// A serve slot: a scheduler thread on top of its loop takes a turn of the
// loop as it is (Scheduler::run): it serves a pending request (the other
// actors' steps run during the collection and the waits), or goes idle, or
// runs a process.
static void serve_slot() {
  if (THREADS == 0 || nondet_bool()) return;
  if (THREADS == 1 || nondet_bool()) {
    thread_come_back(0);
    turn_begin(0);
    scheduler.Scheduler::run(threads[0]);
    turn_end(0);
  } else {
    thread_come_back(1);
    turn_begin(1);
    scheduler.Scheduler::run(threads[1]);
    turn_end(1);
  }
  check_invariants();
}

int main() {
#ifdef CXXV_ESP32_CONFIG
  cxxv_esp32_setup();
#endif
  static_assert(WORD_BIT_SIZE == CXXV_WORD_BITS, "target word width");
  scheduler.mutex_ = &scheduler_mutex;
  scheduler.has_processes_ = &has_processes;
  scheduler.has_threads_ = &has_threads;
  scheduler.gc_condition_ = &gc_condition;
  scheduler.exit_state_ = Scheduler::ExitState();
  scheduler.gc_cross_processes_ = false;
  // The counters start near the wrap (CXXV_HANDOFF_BASE: a job's constant;
  // the steps take them across 2^32), or anywhere (no CXXV_HANDOFF_BASE).
#ifdef CXXV_HANDOFF_BASE
  uint32 base = CXXV_HANDOFF_BASE;
  scheduler.gc_cross_collections_finished_ = base + 1;
#else
  scheduler.gc_cross_collections_finished_ = nondet_uint();
  uint32 base = nondet_uint();
#endif
  scheduler.gc_requests_started_ = base;
  scheduler.gc_requests_finished_ = base;
  scheduler.gc_request_pending_ = false;
  scheduler.gc_request_serving_ = false;
  scheduler.gc_request_untaken_ = 0;
  scheduler.gc_hand_off_give_ups_under_way_ = nondet_uint();
  scheduler.gc_hand_off_give_ups_untaken_ = nondet_uint();
  scheduler.gc_hand_off_give_ups_taken_ = nondet_uint();
  scheduler.ready_count_ = nondet_bool();
  new (&scheduler.threads_) SchedulerThreadList();
  // The scheduler threads started: THREADS, or (CXXV_HANDOFF_ANY_COUNT) any
  // number up to it, none too (hosts, before the first one starts).
#ifdef CXXV_HANDOFF_ANY_COUNT
  int count = nondet_int();
  CXXV_ASSUME(count >= 0 && count <= THREADS);
#else
  int count = THREADS;
#endif
  scheduler.num_threads_ = count;
  for (int t = 0; t < MODELLED_THREADS; t++) {
    tm[t].phase = T_ABSENT;
    tm[t].signalled = false;
    tm[t].preempted = false;
    threads[t]->interpreter()->process_ = nullptr;
    processes[t]->scheduler_thread_ = nullptr;
    processes[t]->signals_ = 0;
    if (t >= count) continue;
    scheduler.threads_.prepend(threads[t]);
    unsigned phase = nondet_uint();
    CXXV_ASSUME(phase >= T_TOP && phase <= T_PRIMITIVE);
    tm[t].phase = static_cast<ThreadPhase>(phase);
    if (phase == T_RUNNING || phase == T_PRIMITIVE) {
      threads[t]->interpreter()->process_ = processes[t];
      processes[t]->scheduler_thread_ = threads[t];
    }
  }
  int requesters = nondet_bool() ? 2 : 1;
  for (int r = 0; r < REQUESTERS; r++) {
    RequesterModel& m = rm[r];
    m.phase = r < requesters ? R_NEW : R_ABSENT;
    m.on_scheduler_thread = r == 1 && count > 0 && nondet_bool();
    m.signalled = m.exit_woken = false;
    m.collected_after_post = m.under_way_finished = false;
    m.taken = m.served_done = false;
    m.served_by = 0;
  }
  // A constant clock (a symbolic one makes the solver's work grow tenfold;
  // the protocol compares times only with each other).
  now = CXXV_HANDOFF_NOW;
  spurious = nondet_bool();
  budget = 1000;
  takes = holder = 0;
  // An interpreter's collection may hold the barrier from the start.
  third_party_holds = nondet_bool();
  if (third_party_holds) {
    scheduler.gc_cross_processes_ = true;
    ghost_take();
  }
  // Steps, a serve slot, steps, a serve slot, steps: every interleaving
  // with up to CXXV_HANDOFF_SERVES serves (and up to CXXV_HANDOFF_STEPS steps
  // between two of them, CXXV_HANDOFF_INNER during each of their waits).
  steps();
  for (int i = 0; i < CXXV_HANDOFF_SERVES; i++) {
    serve_slot();
    steps();
  }
}
