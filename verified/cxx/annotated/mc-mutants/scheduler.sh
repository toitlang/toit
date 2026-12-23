# Copyright (C) 2026 Toit contributors.

# The mutants of the scheduler area's model-checker families (sourced by
# run.sh at the end of its first phase): the scheduler's routing, wakeup,
# collector-ownership, worker-dispatch, teardown and spawn jobs, the event
# monitors, the timer queue and its thread, the FreeRTOS wait, the monitor
# root's scavenge, the process group's lifetime and the EC618 event workers.
# Each mutant is a deliberately broken copy of the code under proof that its
# family's job must reject with exactly the named property, with the
# family's own options (`run.sh --list` shows both command lines).

# sched_mc_prepare FUNC SRC DIR ARGS...: the inputs that run.sh's wrapper
# FUNC (scheduler_delivery, timer_arm, ...) extracts from src/, extracted
# from SRC (a mutant's copy of src/) into DIR instead of $ACXX_WORK: the
# wrapper runs in a subshell with its model-checker call disabled, so the
# extraction is run.sh's own (MUTANT_PREPARE of cpp_violation).
sched_mc_prepare() {
  local func="$1" src="$2" dir="$3"
  shift 3
  rm -rf "$dir" && mkdir -p "$dir" || return 1
  ( REPO_ROOT="${src%/src}"; ACXX_WORK="$dir"; filter=""
    cpp_equivalence() { :; }
    "$func" "$@" )
}
# sched_mc_mutant PREPARE INC NAME ABI BITS HARNESS FILE PROPERTY FROM TO
# [OPTIONS...]: cpp_violation of a family whose inputs run.sh prepares from
# src/. PREPARE is the wrapper and its arguments (words), INC the directory
# it writes (relative to its work directory); the job gets -I of that
# directory first, as the family's job does.
sched_mc_mutant() {
  local prepare="$1" inc="$2" name="$3" abi="$4" bits="$5"
  local dir="$ACXX_WORK/mc-mutant-inc/$name-$(abi_tag "$abi" "$bits")"
  local func="${prepare%% *}" args=""
  [[ "$prepare" == *" "* ]] && args="${prepare#* }"
  shift 5
  local harness="$1" file="$2" property="$3" from="$4" to="$5"
  shift 5
  MUTANT_PREPARE="sched_mc_prepare $func {SRC} $dir $args" cpp_violation "$name" "$abi" "$bits" "$harness" "$file" \
    "$property" "$from" "$to" "-I$dir/$inc" "$@"
}
# sched_mc_variants FAMILY-DEVICE NAME ...: the configurations a mutant runs
# in: LP64, ILP32 and the family's device variant (DEVICE: esp32, abi or
# none). The rest of the arguments are sched_mc_mutant's after NAME ABI BITS,
# with PREPARE's ABI and BITS written as {ABI} and {BITS}, INC's as {BITS}.
sched_mc_variants() {
  local device="$1" prepare="$2" inc="$3" name="$4"
  shift 4
  local abi bits extra
  for abi in LP64 ILP32 "ILP32-$device"; do
    [ "$abi" = ILP32-none ] && continue
    bits=32
    [ "$abi" = LP64 ] && bits=64
    extra=()
    [ "$abi" = ILP32-esp32 ] && extra=("${ESP32_CONFIG[@]}")
    [ "$abi" = ILP32-abi ] && extra=("${DEVICE_ABI_FLAGS[@]}")
    # The device variants prepare their inputs as the family's ILP32 job.
    local p="${prepare//\{ABI\}/ILP32}"
    [ "$abi" = LP64 ] && p="${prepare//\{ABI\}/LP64}"
    spawn sched_mc_mutant "${p//\{BITS\}/$bits}" "${inc//\{BITS\}/$bits}" "$name" "$abi" "$bits" "$@" "${extra[@]}"
  done
}
# sched_mc_plain DEVICE NAME HARNESS FILE PROPERTY FROM TO [OPTIONS...]: the
# same for a family that compiles src/ directly (no prepared inputs).
sched_mc_plain() {
  local device="$1" name="$2"
  shift 2
  local abi bits extra
  for abi in LP64 ILP32 "ILP32-$device"; do
    [ "$abi" = ILP32-none ] && continue
    bits=32
    [ "$abi" = LP64 ] && bits=64
    extra=()
    [ "$abi" = ILP32-esp32 ] && extra=("${ESP32_CONFIG[@]}")
    [ "$abi" = ILP32-abi ] && extra=("${DEVICE_ABI_FLAGS[@]}")
    spawn cpp_violation "$name" "$abi" "$bits" "$@" "${extra[@]}"
  done
}

# ---------------------------------------------------------------- scheduler-delivery
# (send_message_from, send_system_message; harness/scheduler_delivery.cc)

# A refused delivery wakes its receiver even when it was not ended: the
# kill-signal guard of the quota branch dropped (the wakeup of a receiver
# that took no message).
sched_mc_variants esp32 "scheduler_delivery {ABI} {BITS}" "scheduler-delivery-{BITS}" scheduler-delivery-wake-refused \
  scheduler_delivery scheduler.cc "wake the intended receiver after publishing its message" \
  "    if (receiver->signals() & Process::KILL) process_ready(locker, receiver);" \
  "    process_ready(locker, receiver);" --unwind 4
# A process's system-route message is deleted even when the boot process
# queued it (the refusal condition of the delete dropped: a use after free
# of a queued message).
sched_mc_variants esp32 "scheduler_delivery {ABI} {BITS}" "scheduler-delivery-{BITS}" scheduler-delivery-delete-queued \
  scheduler_delivery scheduler.cc "hand the undelivered message to its destructor once under the scheduler lock" \
  "    if (result != MESSAGE_OK) delete message;" "    delete message;" --unwind 4
# A termination notice decides the exit state while the boot process is in
# its destructor (the boot_process_exiting_ guard dropped).
sched_mc_variants esp32 "scheduler_delivery {ABI} {BITS}" "scheduler-delivery-{BITS}" scheduler-delivery-boot-exiting \
  scheduler_delivery scheduler.cc \
  "handle termination only on the system route without a boot process, live or exiting, and only after successful decoding" \
  $'      if (boot_process_exiting_) break;\n' "" --unwind 4
# A sandboxed sender may probe for pids: without a boot process a missing
# receiver equals the (null) boot process, so the sandbox gets
# NO_SUCH_RECEIVER instead of PERMISSION_DENIED (the null check dropped).
sched_mc_variants esp32 "scheduler_delivery {ABI} {BITS}" "scheduler-delivery-{BITS}" scheduler-delivery-probe-null \
  scheduler_delivery scheduler.cc "return the routing outcome after releasing both locks" \
  "    bool allowed = (receiver != null && receiver == boot_process_)" \
  "    bool allowed = (receiver == boot_process_)" --unwind 4

# ---------------------------------------------------------------- scheduler-notify
# (send_notify_message, process_ready; harness/scheduler_notify.cc. Its
# ILP32 jobs were slow (18 GB) until 2026-12-23: the second and third mutant
# run in every configuration, the others at LP64.)

# A newly ready process is queued and announced at the priority it had
# before its pending priority change is applied (the priority read before
# update_priority). (Dropping the TERMINATING guard instead is killed too,
# but by two properties on two paths, so its reported property depends on
# the solver: not used.)
fast_cap scheduler-notify-stale-priority/LP64 8
spawn sched_mc_mutant "scheduler_notify LP64 64" scheduler-notify-64 scheduler-notify-stale-priority LP64 64 \
  scheduler_notify scheduler.cc "notify workers after publishing the receiver at its applied priority" \
  "  uint8 priority = process->update_priority();" \
  $'  uint8 priority = process->priority();\n  process->update_priority();' --unwind 3
# The worker condition is signaled for every new ready process, not only for
# the first one (the transition test of the ready count weakened).
fast_cap scheduler-notify-signal-nonempty/LP64 8
fast_cap scheduler-notify-queue-out-of-range/LP64 8
sched_mc_variants esp32 "scheduler_notify {ABI} {BITS}" "scheduler-notify-{BITS}" scheduler-notify-signal-nonempty \
  scheduler_notify scheduler.cc "signal the first ready entry after mailbox publication" \
  "  if (++ready_count_ == 1) {" "  if (++ready_count_ >= 1) {" --unwind 3
# The idle priority's ready queue is past the end of the array (the
# harness's runs assume an index in range, its main asserts one).
sched_mc_variants esp32 "scheduler_notify {ABI} {BITS}" "scheduler-notify-{BITS}" scheduler-notify-queue-out-of-range \
  scheduler_notify scheduler.h "every priority belongs to one of the ready queues" \
  $'    if (priority != Process::PRIORITY_IDLE) return 3;\n    return 4;' \
  $'    if (priority != Process::PRIORITY_IDLE) return 3;\n    return 5;' --unwind 3
# A process suspended by a collector becomes SCHEDULED on a wakeup instead
# of SUSPENDED_SCHEDULED (it would run while the collector scans it).
fast_cap scheduler-notify-suspended-runs/LP64 8
spawn sched_mc_mutant "scheduler_notify LP64 64" scheduler-notify-64 scheduler-notify-suspended-runs LP64 64 \
  scheduler_notify scheduler.cc "make only an idle receiver newly runnable" \
  $'      process->set_state(Process::SUSPENDED_SCHEDULED);\n    }\n    return;' \
  $'      process->set_state(Process::SCHEDULED);\n    }\n    return;' --unwind 3

# ---------------------------------------------------------------- scheduler-gc-scan
# (Scheduler::gc and its target selection, scan and resumption;
# harness/scheduler_gc_scan.cc)

# An ordinary collector claims a peer collector's barrier waiter (the
# ownership test of claim_gc_target dropped).
sched_mc_variants esp32 "scheduler_gc_scan {ABI} {BITS}" "scheduler-gc-scan-{BITS}" scheduler-gc-scan-claim-peer-waiter \
  scheduler_gc_scan scheduler.cc "only the barrier owner scans a waiter" \
  "if (target->state() == Process::SUSPENDED_AWAITING_GC) return doing_cross_process_gc;" \
  "if (target->state() == Process::SUSPENDED_AWAITING_GC) return true;" --unwind 2
# Suspending a scheduled target removes it from its ready queue but keeps
# it in the ready count.
sched_mc_variants esp32 "scheduler_gc_scan {ABI} {BITS}" "scheduler-gc-scan-{BITS}" scheduler-gc-scan-suspend-count \
  scheduler_gc_scan scheduler.cc "an ordinary target is suspended and absent from the ready queue during its scan" \
  $'    ready_queue(process->priority()).remove(process);\n    ready_count_--;\n  }\n  ASSERT(process->is_suspended());' \
  $'    ready_queue(process->priority()).remove(process);\n  }\n  ASSERT(process->is_suspended());' --unwind 2
# The targets are scanned while the scheduler lock is still held (the
# selection's locked block extended over the scan).
sched_mc_variants esp32 "scheduler_gc_scan {ABI} {BITS}" "scheduler-gc-scan-{BITS}" scheduler-gc-scan-under-lock \
  scheduler_gc_scan scheduler.cc "scan the claimed heap once outside the lock before releasing the barrier" \
  $'      select_gc_targets(locker, &targets, doing_cross_process_gc);\n    }\n\n#ifdef TOIT_SANDBOX_RUST_GC\n    gcs = scan_gc_targets(targets, try_hard || targets_hard);\n#else\n    gcs = scan_gc_targets(targets, try_hard);\n#endif\n' \
  $'      select_gc_targets(locker, &targets, doing_cross_process_gc);\n\n#ifdef TOIT_SANDBOX_RUST_GC\n      gcs = scan_gc_targets(targets, try_hard || targets_hard);\n#else\n      gcs = scan_gc_targets(targets, try_hard);\n#endif\n    }\n' --unwind 2
# The barrier is released without counting the finished collection (the
# requests waiting for the collection under way, gc_on_scheduler_thread,
# would not see it end).
spawn sched_mc_mutant "scheduler_gc_scan LP64 64" scheduler-gc-scan-64 scheduler-gc-scan-uncounted LP64 64 \
  scheduler_gc_scan scheduler.cc "gc: the collection is counted as finished when the barrier is released" \
  $'    gc_cross_processes_ = false;\n    gc_cross_collections_finished_++;\n' $'    gc_cross_processes_ = false;\n' --unwind 2

# ---------------------------------------------------------------- scheduler-worker-handoff
# (Scheduler::run, run_process and the collector they meet;
# harness/scheduler_worker_handoff.cc)

# The heap statistics are published while the process is still bound to
# its worker (the publication moved before the binding is cleared: a
# collector could take the process while it is read).
fast_cap scheduler-worker-handoff-publish-bound/LP64 6
sched_mc_variants esp32 "scheduler_worker_handoff {ABI} {BITS}" "scheduler-worker-handoff-{BITS}" scheduler-worker-handoff-publish-bound \
  scheduler_worker_handoff scheduler.cc \
  "publish the heap statistics once, when asked, from the stopped process, before a collector may take it" \
  $'  process->set_scheduler_thread(null);\n  // For process_stats, if it asked while the process ran: the process\'s\n  // heap as it stopped (it still counts as running, and this thread holds\n  // the lock).\n  if (process->heap_stats_requested()) process->publish_heap_stats();\n' \
  $'  // For process_stats, if it asked while the process ran: the process\'s\n  // heap as it stopped (it still counts as running, and this thread holds\n  // the lock).\n  if (process->heap_stats_requested()) process->publish_heap_stats();\n  process->set_scheduler_thread(null);\n' \
  --unwind 2 --unwindsetname N@toit@S@Scheduler@request_gc_preemption:0:3,N@toit@S@Scheduler@run_process:0:3
# A preempted process is requeued without waiting for a collection in
# progress (the barrier wait replaced by the state change it ends with).
fast_cap scheduler-worker-handoff-requeue-in-gc/LP64 6
sched_mc_variants esp32 "scheduler_worker_handoff {ABI} {BITS}" "scheduler-worker-handoff-{BITS}" scheduler-worker-handoff-requeue-in-gc \
  scheduler_worker_handoff scheduler.cc \
  "hand an idle unbound process to the ready queue only after the GC barrier clears" \
  $'      wait_for_any_gc_to_complete(locker, process, Process::IDLE);\n      process_ready(locker, process);\n      break;' \
  $'      process->set_state(Process::IDLE);\n      process_ready(locker, process);\n      break;' \
  --unwind 2 --unwindsetname N@toit@S@Scheduler@request_gc_preemption:0:3,N@toit@S@Scheduler@run_process:0:3
# Dequeuing a ready process does not decrement the ready count (the worker
# then signals a peer for a process that is no longer queued).
fast_cap scheduler-worker-handoff-dequeue-count/LP64 6
sched_mc_variants esp32 "scheduler_worker_handoff {ABI} {BITS}" "scheduler-worker-handoff-{BITS}" scheduler-worker-handoff-dequeue-count \
  scheduler_worker_handoff scheduler.cc "notify a peer only after detaching the selected process" \
  $'    ready_count_--;\n    return process;' $'    return process;' \
  --unwind 2 --unwindsetname N@toit@S@Scheduler@request_gc_preemption:0:3,N@toit@S@Scheduler@run_process:0:3
# A collection on a scheduler thread asks the process running on that very
# thread to stop (upstream #3460 missing): it can't stop while its thread
# waits in Scheduler::gc, so the collection waits for its deadline (1 s).
fast_cap scheduler-worker-handoff-self-preempt/LP64 6
sched_mc_variants esp32 "scheduler_worker_handoff {ABI} {BITS}" "scheduler-worker-handoff-{BITS}" scheduler-worker-handoff-self-preempt \
  scheduler_worker_handoff scheduler.h \
  "a collection on the running process's own thread never waits for that process to stop" \
  'running != null && running != requester && this != current;' 'running != null && running != requester;' \
  --unwind 2 --unwindsetname N@toit@S@Scheduler@request_gc_preemption:0:3,N@toit@S@Scheduler@run_process:0:3

# ---------------------------------------------------------------- scheduler-teardown
# (terminate_process; harness/scheduler_teardown.cc)

# An exiting boot process stays the boot routing target during its
# unlocked destructor (only its exiting flag set).
sched_mc_variants esp32 "scheduler_teardown {ABI} {BITS}" "scheduler-teardown-{BITS}" scheduler-teardown-boot-target \
  scheduler_teardown scheduler.cc "destroy outside the lock after detaching both the group member and boot routing target" \
  $'    boot_process_ = null;\n    boot_process_exiting_ = true;' $'    boot_process_exiting_ = true;' --unwind 4
# The last member's group is deleted while still linked into the
# scheduler's group list.
sched_mc_variants esp32 "scheduler_teardown {ABI} {BITS}" "scheduler-teardown-{BITS}" scheduler-teardown-group-linked \
  scheduler_teardown scheduler.cc "unlink and dispose the group only after all users finish" \
  $'    group->unlink();\n' "" --unwind 4
# Teardown does not wait for a collection in progress (the barrier at its
# start dropped: the collector may scan the process being destroyed).
sched_mc_variants esp32 "scheduler_teardown {ABI} {BITS}" "scheduler-teardown-{BITS}" scheduler-teardown-no-barrier \
  scheduler_teardown scheduler.cc "prepare the termination notice after pinning the group" \
  $'  wait_for_any_gc_to_complete(locker, process, Process::RUNNING);\n\n  int id = process->id();' \
  $'  int id = process->id();' --unwind 4

# ---------------------------------------------------------------- event-monitor-lifetime
# (EventSource::update_resource_monitor, delete_resource_monitor, the
# notifier root, task_receive_message; harness/event_monitor_lifetime.cc)

# Re-registering a monitor keeps the old monitored object (the update of
# the existing notifier dropped).
sched_mc_variants esp32 "event_monitor_lifetime {ABI} {BITS}" "event-monitor-lifetime-{BITS}" event-monitor-lifetime-keep-object \
  event_monitor_lifetime resource.cc "replace the monitored root without replacing the reusable message" \
  $'    notifier->update_object(monitor);\n' "" --unwind 3 --memory-leak-check
# The registration notifies for a resource without a pending event and
# not for one with (the state test inverted).
sched_mc_variants esp32 "event_monitor_lifetime {ABI} {BITS}" "event-monitor-lifetime-{BITS}" event-monitor-lifetime-pending-inverted \
  event_monitor_lifetime resource.cc "retain the registered object and deliver an already pending event" \
  "  if (r->state() != 0) {" "  if (r->state() == 0) {" --unwind 3 --memory-leak-check

# ---------------------------------------------------------------- scheduler-gc-barrier
# (claim_gc_target, gc_suspend_process, wait_for_any_gc_to_complete;
# harness/scheduler_gc_barrier.cc)

# The barrier wait returns after one wakeup, spurious or not (the loop
# around the condition wait dropped).
sched_mc_variants abi "scheduler_gc_barrier {ABI} {BITS}" "scheduler-gc-barrier-{BITS}" scheduler-gc-barrier-spurious-wake \
  scheduler_gc_barrier scheduler.cc "teardown or dispatch resumes only after the active barrier clears" \
  $'    do {\n      OS::wait(gc_condition_);\n    } while (gc_cross_processes_);' $'    OS::wait(gc_condition_);' --unwind 4
# A collector claims a process that is idle since its last collection (the
# idle-since test dropped).
sched_mc_variants abi "scheduler_gc_barrier {ABI} {BITS}" "scheduler-gc-barrier-{BITS}" scheduler-gc-barrier-claim-idle \
  scheduler_gc_barrier scheduler.cc "select exactly eligible targets belonging to this collector" \
  "if (target->program() == null || target->idle_since_gc()) return false;" \
  "if (target->program() == null) return false;" --unwind 4
# Suspending a scheduled target keeps it in the ready count.
sched_mc_variants abi "scheduler_gc_barrier {ABI} {BITS}" "scheduler-gc-barrier-{BITS}" scheduler-gc-barrier-suspend-count \
  scheduler_gc_barrier scheduler.cc "claim removes exactly one scheduled process and preserves group membership" \
  $'    ready_queue(process->priority()).remove(process);\n    ready_count_--;\n  }\n  ASSERT(process->is_suspended());' \
  $'    ready_queue(process->priority()).remove(process);\n  }\n  ASSERT(process->is_suspended());' --unwind 4

# ---------------------------------------------------------------- scheduler-gc-ownership
# (update_priority, claim, suspension, resumption, process_ready;
# harness/scheduler_gc_ownership.cc)

# Resumption reads the suspended state after overwriting it (the pending
# wakeup is lost: a woken process stays idle).
sched_mc_variants abi "scheduler_gc_ownership {ABI} {BITS}" "scheduler-gc-ownership-{BITS}" scheduler-gc-ownership-resume-lost-wake \
  scheduler_gc_ownership scheduler.cc "retain the pending wake and requested priority until ordinary resumption" \
  $'  bool was_scheduled = process->state() == Process::SUSPENDED_SCHEDULED;\n  process->set_state(Process::IDLE);' \
  $'  process->set_state(Process::IDLE);\n  bool was_scheduled = process->state() == Process::SUSPENDED_SCHEDULED;' --unwind 3
# The collector's target list is released after its first entry only (the
# drain loop became a test).
sched_mc_variants abi "scheduler_gc_ownership {ABI} {BITS}" "scheduler-gc-ownership-{BITS}" scheduler-gc-ownership-resume-first \
  scheduler_gc_ownership scheduler.cc "keep collector and group membership links intact until collector removal" \
  "  while (!targets->is_empty()) {" "  if (!targets->is_empty()) {" --unwind 3

# ---------------------------------------------------------------- scheduler-target-queue
# (the scheduler's lists and ready buckets; harness/scheduler_target_queue.cc)

# The lowest priority selects the bucket one past the last (off by one).
fast_cap scheduler-target-queue-bucket-bound/LP64 5
sched_mc_plain abi scheduler-target-queue-bucket-bound scheduler_target_queue scheduler.h \
  "every priority selects an in-bounds queue, with higher priorities visited first" \
  $'    if (priority != Process::PRIORITY_IDLE) return 3;\n    return 4;' \
  $'    if (priority != Process::PRIORITY_IDLE) return 3;\n    return NUMBER_OF_READY_QUEUES;' --unwind 2
# Popping the last entry of a tailed list leaves its tail at the popped
# element (the tail reset dropped).
fast_cap scheduler-target-queue-stale-tail/LP64 5
sched_mc_plain abi scheduler-target-queue-stale-tail scheduler_target_queue linked.h \
  "pop returns the head and preserves the remaining FIFO" \
  $'    if (this->is_empty()) tail_ = &this->anchor_;\n' "" --unwind 2

# ---------------------------------------------------------------- scheduler-spawn
# (Scheduler::spawn; harness/scheduler_spawn.cc. The family's jobs are slow;
# the mutant is refuted fast at ILP32 and ILP32-abi, slowly at LP64.)

# The group's process quota admits one process too many (>= became >).
slow scheduler-spawn-quota-off-by-one/LP64 7 2420
sched_mc_variants abi "scheduler_spawn {ABI} {BITS}" "scheduler-spawn-{BITS}" scheduler-spawn-quota-off-by-one \
  scheduler_spawn scheduler.cc "check quota and pid exhaustion before allocating notices" \
  "process_group->process_count() >= max_processes" "process_group->process_count() > max_processes" --unwind 9

# ---------------------------------------------------------------- event-notifiers
# (register_monitor_notifier, unregister_monitor_notifier;
# harness/event_notifiers.cc: main, ro_kept and not_oom)

# A failed monitor registration reports ALLOCATION_FAILED instead of
# MALLOC_FAILED (the error of the native allocation confused with the
# heap's).
sched_mc_plain abi event-notifiers-oom-code event_notifiers primitive_events.cc \
  "return the specified error or program null" \
  "  if (!source->update_resource_monitor(resource, process, monitor)) FAIL(MALLOC_FAILED);" \
  "  if (!source->update_resource_monitor(resource, process, monitor)) FAIL(ALLOCATION_FAILED);"
# The read-only clause's mutant (CONTRACTS.toml [prim_readonly]):
# unregistration writes its group proxy argument, an internal byte array
# (which a program image can hold), before the type check.
fast_cap ro-kept-event-notifiers/LP64 6
sched_mc_plain abi ro-kept-event-notifiers event_notifiers primitive_events.cc \
  "ro_kept: an argument that can be a program-heap object is unchanged" \
  $'PRIMITIVE(unregister_monitor_notifier) {\n' \
  $'PRIMITIVE(unregister_monitor_notifier) {\n  if (is_byte_array(__args[0]) && !ByteArray::cast(__args[0])->has_external_address()) ByteArray::cast(__args[0])->clear_external_address();\n'
# The not_oom group: unregistration's source check failing with
# MALLOC_FAILED. The harness states not_oom for a null object that is a heap
# reference (CXXV_NOT_OOM_OR_NULL; since this branch the null object is the
# extern word or one, before only the word: the property was vacuous) and
# the exact result on every path; -DCXXV_HEAP_NULL (always the heap
# reference) states not_oom on every unregistration. Under that option the
# unmutated harness has a spurious violation of "return the specified
# error or program null" on a registration path (the error word converted
# to a pointer twice, once into the static null_words that ESBMC places at
# a small address, once to an invalid object: README, "How a mutant's
# verdict is decided"); which of the two ESBMC prints first is the
# solver's choice (LP64 and ILP32-abi on 2026-12-03, ILP32 since
# e188dc158), and the recheck (mc-verdict.sh) decides not_oom. The mutant
# runs at ILP32 only (the family's other mutants cover its other
# configuration classes).
spawn cpp_violation not-oom-event-notifiers ILP32 32 event_notifiers primitive_events.cc \
  "not_oom: the result of unregistration is no out-of-memory error" \
  "    if (source == null) FAIL(WRONG_OBJECT_TYPE);" \
  "    if (source == null) FAIL(MALLOC_FAILED);" -DCXXV_HEAP_NULL

# ---------------------------------------------------------------- timer-arm, timer-arm-deadline
# (TimerEventSource::arm, on_unregister_resource, primitive arm;
# harness/timer_arm.cc: main, ro_kept and not_oom)

# Arming a timer with the same deadline as the queue's head wakes the timer
# thread (< became <=).
sched_mc_variants abi "timer_arm {ABI} {BITS}" "timer-arm-{BITS}" timer-arm-signal-equal \
  timer_arm event_sources/timer.cc "wake exactly for an empty queue or a newly earlier deadline" \
  "bool should_signal = head == null || timeout < head->timeout();" \
  "bool should_signal = head == null || timeout <= head->timeout();" \
  --unwind 4 --unwindsetname __memcpy_impl:0:9
# The read-only clause's mutant: arm writes its timer argument, an internal
# byte array (which a program image can hold), before the type check.
fast_cap ro-kept-timer-arm/LP64 7
sched_mc_variants abi "timer_arm {ABI} {BITS}" "timer-arm-{BITS}" ro-kept-timer-arm \
  timer_arm resources/timer.cc "ro_kept: an argument that can be a program-heap object is unchanged" \
  $'PRIMITIVE(arm) {\n' \
  $'PRIMITIVE(arm) {\n  if (is_byte_array(__args[0]) && !ByteArray::cast(__args[0])->has_external_address()) ByteArray::cast(__args[0])->clear_external_address();\n' \
  --unwind 4 --unwindsetname __memcpy_impl:0:9
# The same in the deadline-snapshot job (its ro_kept clauses).
fast_cap ro-kept-timer-arm-deadline/LP64 7
sched_mc_variants abi "timer_arm_deadline {ABI} {BITS}" "timer-arm-deadline-{BITS}" ro-kept-timer-arm-deadline \
  timer_arm resources/timer.cc "ro_kept: an argument that can be a program-heap object is unchanged" \
  $'PRIMITIVE(arm) {\n' \
  $'PRIMITIVE(arm) {\n  if (is_byte_array(__args[0]) && !ByteArray::cast(__args[0])->has_external_address()) ByteArray::cast(__args[0])->clear_external_address();\n' \
  -DCXXV_DEADLINE_SNAPSHOT --unwind 4 --unwindsetname __memcpy_impl:0:9

# ---------------------------------------------------------------- timer-dispatch
# (TimerEventSource::entry, EventSource::dispatch, try_notify;
# harness/timer_dispatch.cc)

# After delivering a timer the thread waits for the next deadline with the
# stale time sample (the accuracy test of the wait dropped).
fast_cap timer-dispatch-stale-wait/LP64 7
sched_mc_variants none "timer_dispatch {ABI} {BITS}" "timer-dispatch-{BITS}" timer-dispatch-stale-wait \
  timer_dispatch event_sources/timer.cc "wait for the first future deadline using a fresh time sample" \
  "        if (time_is_accurate) OS::wait_us(timer_changed_, delay_us);" \
  "        OS::wait_us(timer_changed_, delay_us);" --unwind 3
# A due timer's event is delivered before the timer is unlinked from the
# queue (the two steps swapped).
spawn sched_mc_mutant "timer_dispatch ILP32 32" timer-dispatch-32 timer-dispatch-deliver-linked ILP32 32 \
  timer_dispatch event_sources/timer.cc "unlink each due timer once in queue order before delivering its event" \
  $'      timers_.remove_first();\n      dispatch(locker, next, 0);' \
  $'      dispatch(locker, next, 0);\n      timers_.remove_first();' --unwind 3

# ---------------------------------------------------------------- freertos-wait
# (the FreeRTOS OS::wait_us; harness/freertos_wait.cc; ILP32 only)

# A zero wait blocks for a tick instead of returning (<= became <).
spawn sched_mc_mutant "freertos_wait ILP32 32" freertos-wait-32 freertos-wait-zero ILP32 32 \
  freertos_wait os_freertos.h "skip expired waits and propagate the RTOS result for positive waits" \
  "    if (us <= 0LL) return false;" "    if (us < 0LL) return false;"
# The tick clamp lets portMAX_DELAY through, which FreeRTOS reads as an
# infinite wait (>= became >).
spawn sched_mc_mutant "freertos_wait ILP32 32" freertos-wait-32 freertos-wait-clamp ILP32 32 \
  freertos_wait os_freertos.h "use a finite, positive tick count" \
  "    if (ticks >= portMAX_DELAY) ticks = portMAX_DELAY - 1;" "    if (ticks > portMAX_DELAY) ticks = portMAX_DELAY - 1;"

# ---------------------------------------------------------------- monitor-scavenge-*
# (the monitor root's scavenge; harness/monitor_scavenge.cc, one family per
# mode; the code under test is two_space_heap.cc's ScavengeVisitor)

# YOUNG: a root reaching an already forwarded young object is not recorded
# on its card (the card write of the forwarded path dropped).
sched_mc_variants none "monitor_scavenge {ABI} {BITS} YOUNG" "monitor-scavenge-young-{BITS}" monitor-scavenge-young-forwarded-card \
  monitor_scavenge third_party/dartino/two_space_heap.cc \
  "record each young reference on its own card even when already forwarded" \
  $'    if (in_to_space(destination)) *record_ = GcMetadata::NEW_SPACE_POINTERS;\n' "" \
  -DCXXV_MONITOR_MODE=YOUNG --unwind 3 --unwindsetname __memcpy_impl:0:17 --boolector
# PROMOTED: a promoted object's root is recorded as a new-space pointer (the
# card write of the promotion-failure branch moved out of it).
sched_mc_variants none "monitor_scavenge {ABI} {BITS} PROMOTED" "monitor-scavenge-promoted-{BITS}" monitor-scavenge-promoted-card \
  monitor_scavenge third_party/dartino/two_space_heap.cc \
  "record each young reference on its own card even when already forwarded" \
  $'        moved_object = clone_into_space(program_, old_object, &to_);\n        *record_ = GcMetadata::NEW_SPACE_POINTERS;\n      }\n' \
  $'        moved_object = clone_into_space(program_, old_object, &to_);\n      }\n      *record_ = GcMetadata::NEW_SPACE_POINTERS;\n' \
  -DCXXV_MONITOR_MODE=PROMOTED --unwind 3 --unwindsetname __memcpy_impl:0:17 --boolector
# PROMOTION_FAILED: a failed promotion does not request an old-space
# collection.
sched_mc_variants none "monitor_scavenge {ABI} {BITS} PROMOTION_FAILED" "monitor-scavenge-promotion_failed-{BITS}" monitor-scavenge-promotion_failed-no-request \
  monitor_scavenge third_party/dartino/two_space_heap.cc \
  "preserve a prior GC request and request old-space collection on promotion failure" \
  $'        trigger_old_space_gc_ = true;\n' "" \
  -DCXXV_MONITOR_MODE=PROMOTION_FAILED --unwind 3 --unwindsetname __memcpy_impl:0:17 --boolector

# ---------------------------------------------------------------- process-group-lifetime
# (begin_process_teardown, finish_process_teardown;
# harness/process_group_lifetime.cc)

# A destructor does not pin its group (the pending-teardown count is not
# incremented: the group can be released under it).
sched_mc_plain none process-group-lifetime-unpinned process_group_lifetime process_group.cc \
  "unregister the exiting member while retaining the other and pinning the group" \
  $'  ++pending_teardowns_;\n' "" --unwind 4

# ---------------------------------------------------------------- ec618-event-worker-start
# (the timer and EC618 event sources' start and stop; EC618 device job,
# harness/event_worker_start.cc)

# The EC618 event source retires its singleton only after the blocking STOP
# send (producers can still publish into the closing mailbox).
spawn sched_mc_mutant event_worker_start ec618-event-worker-start ec618-event-worker-start-late-retire ILP32 32 \
  event_worker_start event_sources/uart_ec618.cc "producer holds the live mailbox through publication" \
  $'  instance_.store(null, std::memory_order_release);\n  Event stop_event = { Event::STOP, 0 };\n  if (xQueueSend(queue_, &stop_event, portMAX_DELAY) != pdTRUE) FATAL("Failed to stop EC618 event worker");\n' \
  $'  Event stop_event = { Event::STOP, 0 };\n  if (xQueueSend(queue_, &stop_event, portMAX_DELAY) != pdTRUE) FATAL("Failed to stop EC618 event worker");\n  instance_.store(null, std::memory_order_release);\n' \
  --unwind 35
# The timer source publishes its singleton before its worker is spawned.
spawn sched_mc_mutant event_worker_start ec618-event-worker-start ec618-event-worker-start-publish-early ILP32 32 \
  event_worker_start event_sources/timer.cc "spawn requires its resource and precedes publication" \
  $'  if (!spawn()) FATAL("Failed to start timer worker");\n  instance_ = this;' \
  $'  instance_ = this;\n  if (!spawn()) FATAL("Failed to start timer worker");' \
  --unwind 35

# ---------------------------------------------------------------- scheduler-gc-handoff
# (gc_on_scheduler_thread's steps, serve_gc_request, the scheduler loop's
# branch and tail, terminate_execution; harness/scheduler_gc_handoff.cc. Two
# families: scheduler-gc-handoff with a serve, scheduler-gc-handoff-steps
# without one but with longer runs and any number of threads, none too.
# The options of each are run.sh's SCHEDULER_GC_HANDOFF_SERVE and _STEPS.)

# A request posted while one is being served waits for the collection under
# way, which may have passed the caller's garbage (the ticket is the
# collection started last, not the next one).
sched_mc_variants abi "scheduler_gc_handoff scheduler-gc-handoff {ABI} {BITS}" "scheduler-gc-handoff-{BITS}" scheduler-gc-handoff-ticket-started \
  scheduler_gc_handoff scheduler.cc "P5: a requester returns true only after a collection that started after its request finished" \
  "  hand_off->ticket = gc_requests_started_ + 1;" "  hand_off->ticket = gc_requests_started_;" \
  "${SCHEDULER_GC_HANDOFF_SERVE[@]}"
# A request waits for the collection after the next one (ticket one too
# far): the counters' invariant.
spawn sched_mc_mutant "scheduler_gc_handoff scheduler-gc-handoff-steps LP64 64" scheduler-gc-handoff-steps-64 scheduler-gc-handoff-ticket-ahead LP64 64 \
  scheduler_gc_handoff scheduler.cc "I3: an untaken request waits for the next collection to start" \
  "  hand_off->ticket = gc_requests_started_ + 1;" "  hand_off->ticket = gc_requests_started_ + 2;" \
  "${SCHEDULER_GC_HANDOFF_STEPS[@]}"
# A request that no thread waits for any more stays pending (the give-up
# withdraws its count but not the request): a scheduler thread serves a
# collection nobody asked for.
spawn sched_mc_mutant "scheduler_gc_handoff scheduler-gc-handoff LP64 64" scheduler-gc-handoff-64 scheduler-gc-handoff-withdraw-kept LP64 64 \
  scheduler_gc_handoff scheduler.cc "U: a scheduler thread serves only a collection that a waiting thread requested" \
  "    if (!taken && --gc_request_untaken_ == 0) gc_request_pending_ = false;" "    if (!taken) --gc_request_untaken_;" \
  "${SCHEDULER_GC_HANDOFF_SERVE[@]}"
# A second thread serves a request while one is being served (the loop's
# !gc_request_serving_ dropped).
spawn sched_mc_mutant "scheduler_gc_handoff scheduler-gc-handoff LP64 64" scheduler-gc-handoff-64 scheduler-gc-handoff-serving-dropped LP64 64 \
  scheduler_gc_handoff scheduler.cc "I2: one requested collection at a time" \
  "    if (gc_request_pending_ && !gc_request_serving_) {" "    if (gc_request_pending_) {" \
  "${SCHEDULER_GC_HANDOFF_SERVE[@]}"
# A requester that gives up withdraws the request although another thread
# still waits for it untaken.
sched_mc_variants abi "scheduler_gc_handoff scheduler-gc-handoff-steps {ABI} {BITS}" "scheduler-gc-handoff-steps-{BITS}" scheduler-gc-handoff-give-up-clears \
  scheduler_gc_handoff scheduler.cc "I4: a request is pending exactly while a thread waits for it untaken" \
  "    if (!taken && --gc_request_untaken_ == 0) gc_request_pending_ = false;" \
  $'    if (!taken) gc_request_untaken_--;\n    gc_request_pending_ = false;' \
  "${SCHEDULER_GC_HANDOFF_STEPS[@]}"
# A requester that gives up untaken is not counted off (the decrement
# dropped): the request stays pending after its last waiter left.
spawn sched_mc_mutant "scheduler_gc_handoff scheduler-gc-handoff-steps LP64 64" scheduler-gc-handoff-steps-64 scheduler-gc-handoff-no-decrement LP64 64 \
  scheduler_gc_handoff scheduler.cc "I4: a request is pending exactly while a thread waits for it untaken" \
  "    if (!taken && --gc_request_untaken_ == 0) gc_request_pending_ = false;" \
  "    if (!taken && gc_request_untaken_ == 1) gc_request_pending_ = false;" \
  "${SCHEDULER_GC_HANDOFF_STEPS[@]}"
# The served collection's end is not signalled: the requesters find it only
# at their deadlines (a lost wake-up).
spawn sched_mc_mutant "scheduler_gc_handoff scheduler-gc-handoff LP64 64" scheduler-gc-handoff-64 scheduler-gc-handoff-serve-no-signal LP64 64 \
  scheduler_gc_handoff scheduler.cc "L: a requester woken only by its deadline finds no collection finished (no lost wake-up)" \
  $'  gc_requests_finished_++;\n  OS::signal_all(gc_condition_);\n}' $'  gc_requests_finished_++;\n}' \
  "${SCHEDULER_GC_HANDOFF_SERVE[@]}"
# A requester whose collection has just finished does not see it (> for >=
# in the finished test) and gives up.
spawn sched_mc_mutant "scheduler_gc_handoff scheduler-gc-handoff LP64 64" scheduler-gc-handoff-64 scheduler-gc-handoff-finished-strict LP64 64 \
  scheduler_gc_handoff scheduler.cc "G: a requester whose collection finished doesn't give up" \
  "  if (static_cast<int32>(gc_requests_finished_ - hand_off->ticket) >= 0) return GC_HAND_OFF_COLLECTED;" \
  "  if (static_cast<int32>(gc_requests_finished_ - hand_off->ticket) > 0) return GC_HAND_OFF_COLLECTED;" \
  "${SCHEDULER_GC_HANDOFF_SERVE[@]}"
# A taken request is treated as untaken (> for >= in the taken test): its
# requester gives up at the shorter deadline while it is being served, and
# counts itself off the untaken requests.
spawn sched_mc_mutant "scheduler_gc_handoff scheduler-gc-handoff LP64 64" scheduler-gc-handoff-64 scheduler-gc-handoff-taken-strict LP64 64 \
  scheduler_gc_handoff scheduler.cc "I4: a request is pending exactly while a thread waits for it untaken" \
  "  bool taken = static_cast<int32>(gc_requests_started_ - hand_off->ticket) >= 0;" \
  "  bool taken = static_cast<int32>(gc_requests_started_ - hand_off->ticket) > 0;" \
  "${SCHEDULER_GC_HANDOFF_SERVE[@]}"
# The two wait bounds swapped: an untaken request waits the total bound.
sched_mc_variants abi "scheduler_gc_handoff scheduler-gc-handoff-steps {ABI} {BITS}" "scheduler-gc-handoff-steps-{BITS}" scheduler-gc-handoff-timeouts-swapped \
  scheduler_gc_handoff scheduler.cc "P7: a request no scheduler thread has taken waits at most GC_HAND_OFF_TAKE_US" \
  "(taken ? GC_HAND_OFF_TOTAL_US : GC_HAND_OFF_TAKE_US)" "(taken ? GC_HAND_OFF_TAKE_US : GC_HAND_OFF_TOTAL_US)" \
  "${SCHEDULER_GC_HANDOFF_STEPS[@]}"
# A call made while a collection of every process holds the barrier posts
# a request instead of waiting for that collection (the branch dropped).
spawn sched_mc_mutant "scheduler_gc_handoff scheduler-gc-handoff-steps LP64 64" scheduler-gc-handoff-steps-64 scheduler-gc-handoff-no-barrier-branch LP64 64 \
  scheduler_gc_handoff scheduler.cc "P5: a call waits for the collection under way exactly when there is one" \
  $'  if (gc_cross_processes_) {\n    // A collection of every process is under way' $'  if (false) {\n    // A collection of every process is under way' \
  "${SCHEDULER_GC_HANDOFF_STEPS[@]}"
# A request does not wake the idle scheduler threads (has_processes_'s
# signal dropped): nothing serves it.
spawn sched_mc_mutant "scheduler_gc_handoff scheduler-gc-handoff-steps LP64 64" scheduler-gc-handoff-steps-64 scheduler-gc-handoff-no-wake LP64 64 \
  scheduler_gc_handoff scheduler.cc "I6: a pending request has a scheduler thread on its way back to the loop" \
  $'  OS::signal_all(has_processes_);\n  return continue_gc_hand_off(hand_off, wait_us);' $'  return continue_gc_hand_off(hand_off, wait_us);' \
  "${SCHEDULER_GC_HANDOFF_STEPS[@]}"
# The served collection runs with the scheduler lock held (the Unlocker
# dropped).
spawn sched_mc_mutant "scheduler_gc_handoff scheduler-gc-handoff LP64 64" scheduler-gc-handoff-64 scheduler-gc-handoff-serve-locked LP64 64 \
  scheduler_gc_handoff scheduler.cc "P1: the served collection is gc(null, true, true), without the scheduler lock" \
  $'  { Unlocker unlock(locker);\n    // This thread runs no process' $'  {\n    // This thread runs no process' \
  "${SCHEDULER_GC_HANDOFF_SERVE[@]}"
# Review defect A2 again: a serve whose gc() found the barrier taken (and
# collected nothing) reports its collection finished at once.
sched_mc_variants abi "scheduler_gc_handoff scheduler-gc-handoff {ABI} {BITS}" "scheduler-gc-handoff-{BITS}" scheduler-gc-handoff-a2-no-wait \
  scheduler_gc_handoff scheduler.cc "P5: a requester returns true only after a collection that started after its request finished" \
  "  if (!collected) {" "  if (false) {" \
  "${SCHEDULER_GC_HANDOFF_SERVE[@]}"
# Review weakness B3 again: a call that found a collection under way waits
# until the barrier is free, not until that collection has finished (a
# later one may hold it again: ABA).
spawn sched_mc_mutant "scheduler_gc_handoff scheduler-gc-handoff-steps LP64 64" scheduler-gc-handoff-steps-64 scheduler-gc-handoff-b3-flag LP64 64 \
  scheduler_gc_handoff scheduler.cc "B3: a requester returns once the collection under way finished" \
  "    if (gc_cross_collections_finished_ != hand_off->seen) return GC_HAND_OFF_COLLECTED;" \
  "    if (!gc_cross_processes_) return GC_HAND_OFF_COLLECTED;" \
  "${SCHEDULER_GC_HANDOFF_STEPS[@]}"
# Review defect A3 again: taken requests stay counted (the waiter count of
# before): a request outlives its last waiter, and a scheduler thread later
# serves a collection nobody waits for. (The unrequested collection itself
# needs a second serve: the slow tier's scheduler-gc-handoff-two; within
# these bounds the count that outlives the requests is the violation.)
spawn sched_mc_mutant "scheduler_gc_handoff scheduler-gc-handoff LP64 64" scheduler-gc-handoff-64 scheduler-gc-handoff-a3-waiters LP64 64 \
  scheduler_gc_handoff scheduler.cc "I4: a request is pending exactly while a thread waits for it untaken" \
  $'  gc_request_untaken_ = 0;\n' "" \
  "${SCHEDULER_GC_HANDOFF_SERVE[@]}"
# Review defect A4 again: at exit a thread that is no scheduler thread
# collects in place, on its own stack.
sched_mc_variants abi "scheduler_gc_handoff scheduler-gc-handoff-steps {ABI} {BITS}" "scheduler-gc-handoff-steps-{BITS}" scheduler-gc-handoff-a4-in-place \
  scheduler_gc_handoff scheduler.cc "P9: at exit a thread that is no scheduler thread gets no collection" \
  "  if (has_exit_reason()) return GC_HAND_OFF_FAILED;" "  if (has_exit_reason()) return GC_HAND_OFF_IN_PLACE;" \
  "${SCHEDULER_GC_HANDOFF_STEPS[@]}"
# Review defect A4 again: a scheduler thread leaves its loop without waking
# the requesters (the loop tail's signal dropped): they wait out their
# deadlines at exit.
spawn sched_mc_mutant "scheduler_gc_handoff scheduler-gc-handoff-steps LP64 64" scheduler-gc-handoff-steps-64 scheduler-gc-handoff-a4-tail-silent LP64 64 \
  scheduler_gc_handoff scheduler.cc "E: a requester waiting at exit is woken when the scheduler threads stop serving" \
  $'  // Wake the threads waiting in gc_on_scheduler_thread: no request is\n  // served any more.\n  OS::signal_all(gc_condition_);\n' "" \
  "${SCHEDULER_GC_HANDOFF_STEPS[@]}"
# Every other condition, wait and signal of the hand-off's functions
# (start_gc_hand_off, continue_gc_hand_off, serve_gc_request, the loop's
# turn, terminate_execution): one mutant each, LP64 (the review of the
# fixes, opentoit-sandbox-artifacts/review-gc-handoff-fix; the table in
# opentoit-sandbox-artifacts/gc-handoff-fix/README.md). Equivalent, so not
# here: serve_gc_request's "if (!collected)" as "if (true)" and its wait
# without "gc_cross_processes_ &&" (since the count is read before gc(),
# a gc() that held the barrier, or a holder that released it, has moved
# the count, so the loop doesn't run); the statistics' increments.
# A scheduler thread hands its collection off.
spawn sched_mc_mutant "scheduler_gc_handoff scheduler-gc-handoff-steps LP64 64" scheduler-gc-handoff-steps-64 scheduler-gc-handoff-sched-not-in-place LP64 64 \
  scheduler_gc_handoff scheduler.cc "P9: a scheduler thread collects in place" \
  "    if (thread == current) return GC_HAND_OFF_IN_PLACE;" "    if (false && thread == current) return GC_HAND_OFF_IN_PLACE;" \
  "${SCHEDULER_GC_HANDOFF_STEPS[@]}"
# Before the first scheduler thread starts, a request waits for nobody.
spawn sched_mc_mutant "scheduler_gc_handoff scheduler-gc-handoff-steps LP64 64" scheduler-gc-handoff-steps-64 scheduler-gc-handoff-no-threads-hand-off LP64 64 \
  scheduler_gc_handoff scheduler.cc "I6: a pending request has a scheduler thread on its way back to the loop" \
  "  if (num_threads_ == 0) return GC_HAND_OFF_IN_PLACE;" "  if (false) return GC_HAND_OFF_IN_PLACE;" \
  "${SCHEDULER_GC_HANDOFF_STEPS[@]}"
# A thread that is no scheduler thread collects in place while scheduler
# threads run.
spawn sched_mc_mutant "scheduler_gc_handoff scheduler-gc-handoff-steps LP64 64" scheduler-gc-handoff-steps-64 scheduler-gc-handoff-threads-in-place LP64 64 \
  scheduler_gc_handoff scheduler.cc "P9: a thread that is no scheduler thread collects in place only before the first scheduler thread starts" \
  "  if (num_threads_ == 0) return GC_HAND_OFF_IN_PLACE;" "  if (num_threads_ != 0) return GC_HAND_OFF_IN_PLACE;" \
  "${SCHEDULER_GC_HANDOFF_STEPS[@]}"
# The barrier branch is taken when the barrier is free.
spawn sched_mc_mutant "scheduler_gc_handoff scheduler-gc-handoff-steps LP64 64" scheduler-gc-handoff-steps-64 scheduler-gc-handoff-barrier-negated LP64 64 \
  scheduler_gc_handoff scheduler.cc "P5: a call waits for the collection under way exactly when there is one" \
  $'  if (gc_cross_processes_) {\n    // A collection of every' $'  if (!gc_cross_processes_) {\n    // A collection of every' \
  "${SCHEDULER_GC_HANDOFF_STEPS[@]}"
# The barrier branch counts from a stale count.
spawn sched_mc_mutant "scheduler_gc_handoff scheduler-gc-handoff-steps LP64 64" scheduler-gc-handoff-steps-64 scheduler-gc-handoff-seen-ahead LP64 64 \
  scheduler_gc_handoff scheduler.cc "P5: a requester that found a collection under way returns true only after that one finished" \
  "    hand_off->seen = gc_cross_collections_finished_;" "    hand_off->seen = gc_cross_collections_finished_ - 1;" \
  "${SCHEDULER_GC_HANDOFF_STEPS[@]}"
# A request is not marked pending.
spawn sched_mc_mutant "scheduler_gc_handoff scheduler-gc-handoff-steps LP64 64" scheduler-gc-handoff-steps-64 scheduler-gc-handoff-no-pending LP64 64 \
  scheduler_gc_handoff scheduler.cc "I4: a request is pending exactly while a thread waits for it untaken" \
  $'  gc_request_pending_ = true;\n' "" \
  "${SCHEDULER_GC_HANDOFF_STEPS[@]}"
# A request is not counted untaken.
spawn sched_mc_mutant "scheduler_gc_handoff scheduler-gc-handoff-steps LP64 64" scheduler-gc-handoff-steps-64 scheduler-gc-handoff-no-untaken-inc LP64 64 \
  scheduler_gc_handoff scheduler.cc "I4: a request is pending exactly while a thread waits for it untaken" \
  $'  gc_request_untaken_++;\n' "" \
  "${SCHEDULER_GC_HANDOFF_STEPS[@]}"
# The running processes are not asked to stop for a request.
spawn sched_mc_mutant "scheduler_gc_handoff scheduler-gc-handoff-steps LP64 64" scheduler-gc-handoff-steps-64 scheduler-gc-handoff-no-preempt LP64 64 \
  scheduler_gc_handoff scheduler.cc "I6: a pending request has a scheduler thread on its way back to the loop" \
  "    if (running != null) running->signal(Process::PREEMPT);" "    if (false) running->signal(Process::PREEMPT);" \
  "${SCHEDULER_GC_HANDOFF_STEPS[@]}"
# The barrier branch never sees its collection finish.
spawn sched_mc_mutant "scheduler_gc_handoff scheduler-gc-handoff-steps LP64 64" scheduler-gc-handoff-steps-64 scheduler-gc-handoff-cross-never LP64 64 \
  scheduler_gc_handoff scheduler.cc "B3: a requester returns once the collection under way finished" \
  "    if (gc_cross_collections_finished_ != hand_off->seen) return GC_HAND_OFF_COLLECTED;" "    if (false) return GC_HAND_OFF_COLLECTED;" \
  "${SCHEDULER_GC_HANDOFF_STEPS[@]}"
# The barrier branch returns while its collection still runs.
spawn sched_mc_mutant "scheduler_gc_handoff scheduler-gc-handoff-steps LP64 64" scheduler-gc-handoff-steps-64 scheduler-gc-handoff-cross-equal LP64 64 \
  scheduler_gc_handoff scheduler.cc "P5: a requester that found a collection under way returns true only after that one finished" \
  "    if (gc_cross_collections_finished_ != hand_off->seen) return GC_HAND_OFF_COLLECTED;" "    if (gc_cross_collections_finished_ == hand_off->seen) return GC_HAND_OFF_COLLECTED;" \
  "${SCHEDULER_GC_HANDOFF_STEPS[@]}"
# The barrier branch gives up after the untaken bound.
spawn sched_mc_mutant "scheduler_gc_handoff scheduler-gc-handoff-steps LP64 64" scheduler-gc-handoff-steps-64 scheduler-gc-handoff-cross-take LP64 64 \
  scheduler_gc_handoff scheduler.cc "P7: a requester gives up only at its deadline or at exit" \
  "    int64 deadline = hand_off->start + GC_HAND_OFF_TOTAL_US;" "    int64 deadline = hand_off->start + GC_HAND_OFF_TAKE_US;" \
  "${SCHEDULER_GC_HANDOFF_STEPS[@]}"
# The barrier branch ignores the exit (waits until its deadline).
spawn sched_mc_mutant "scheduler_gc_handoff scheduler-gc-handoff-steps LP64 64" scheduler-gc-handoff-steps-64 scheduler-gc-handoff-cross-ignores-exit LP64 64 \
  scheduler_gc_handoff scheduler.cc "E: a requester doesn't wait again once the VM exits" \
  $'    if (now >= deadline || has_exit_reason()) {\n      gc_hand_off_give_ups_under_way_++;' $'    if (now >= deadline) {\n      gc_hand_off_give_ups_under_way_++;' \
  "${SCHEDULER_GC_HANDOFF_STEPS[@]}"
# The barrier branch ignores its deadline.
spawn sched_mc_mutant "scheduler_gc_handoff scheduler-gc-handoff-steps LP64 64" scheduler-gc-handoff-steps-64 scheduler-gc-handoff-cross-no-deadline LP64 64 \
  scheduler_gc_handoff scheduler.cc "P7: a requester waits at most GC_HAND_OFF_TOTAL_US after its call" \
  $'    if (now >= deadline || has_exit_reason()) {\n      gc_hand_off_give_ups_under_way_++;' $'    if (has_exit_reason()) {\n      gc_hand_off_give_ups_under_way_++;' \
  "${SCHEDULER_GC_HANDOFF_STEPS[@]}"
# The barrier branch waits once more at its deadline (> for >=).
spawn sched_mc_mutant "scheduler_gc_handoff scheduler-gc-handoff-steps LP64 64" scheduler-gc-handoff-steps-64 scheduler-gc-handoff-cross-late LP64 64 \
  scheduler_gc_handoff scheduler.cc "P7: a requester waits at most GC_HAND_OFF_TOTAL_US after its call" \
  $'    if (now >= deadline || has_exit_reason()) {\n      gc_hand_off_give_ups_under_way_++;' $'    if (now > deadline || has_exit_reason()) {\n      gc_hand_off_give_ups_under_way_++;' \
  "${SCHEDULER_GC_HANDOFF_STEPS[@]}"
# A request ignores the exit (the review's M2).
spawn sched_mc_mutant "scheduler_gc_handoff scheduler-gc-handoff-steps LP64 64" scheduler-gc-handoff-steps-64 scheduler-gc-handoff-ignores-exit LP64 64 \
  scheduler_gc_handoff scheduler.cc "E: a requester doesn't wait again once the VM exits" \
  $'  if (now >= deadline || has_exit_reason()) {\n    // Not taken yet' $'  if (now >= deadline) {\n    // Not taken yet' \
  "${SCHEDULER_GC_HANDOFF_STEPS[@]}"
# A request ignores its deadline.
spawn sched_mc_mutant "scheduler_gc_handoff scheduler-gc-handoff-steps LP64 64" scheduler-gc-handoff-steps-64 scheduler-gc-handoff-no-deadline LP64 64 \
  scheduler_gc_handoff scheduler.cc "P7: a requester waits at most GC_HAND_OFF_TOTAL_US after its call" \
  $'  if (now >= deadline || has_exit_reason()) {\n    // Not taken yet' $'  if (has_exit_reason()) {\n    // Not taken yet' \
  "${SCHEDULER_GC_HANDOFF_STEPS[@]}"
# A request waits once more at its deadline (> for >=).
spawn sched_mc_mutant "scheduler_gc_handoff scheduler-gc-handoff-steps LP64 64" scheduler-gc-handoff-steps-64 scheduler-gc-handoff-late LP64 64 \
  scheduler_gc_handoff scheduler.cc "P7: a requester waits at most GC_HAND_OFF_TOTAL_US after its call" \
  $'  if (now >= deadline || has_exit_reason()) {\n    // Not taken yet' $'  if (now > deadline || has_exit_reason()) {\n    // Not taken yet' \
  "${SCHEDULER_GC_HANDOFF_STEPS[@]}"
# A taken request that gives up decrements the untaken count.
spawn sched_mc_mutant "scheduler_gc_handoff scheduler-gc-handoff LP64 64" scheduler-gc-handoff-64 scheduler-gc-handoff-taken-decrements LP64 64 \
  scheduler_gc_handoff scheduler.cc "I4: a request is pending exactly while a thread waits for it untaken" \
  "    if (!taken && --gc_request_untaken_ == 0) gc_request_pending_ = false;" "    if (--gc_request_untaken_ == 0) gc_request_pending_ = false;" \
  "${SCHEDULER_GC_HANDOFF_SERVE[@]}"
# A serve leaves the request pending.
spawn sched_mc_mutant "scheduler_gc_handoff scheduler-gc-handoff LP64 64" scheduler-gc-handoff-64 scheduler-gc-handoff-serve-keeps-pending LP64 64 \
  scheduler_gc_handoff scheduler.cc "I4: a request is pending exactly while a thread waits for it untaken" \
  $'  gc_request_pending_ = false;\n  gc_request_untaken_ = 0;' "  gc_request_untaken_ = 0;" \
  "${SCHEDULER_GC_HANDOFF_SERVE[@]}"
# A serve doesn't mark itself.
spawn sched_mc_mutant "scheduler_gc_handoff scheduler-gc-handoff LP64 64" scheduler-gc-handoff-64 scheduler-gc-handoff-serve-no-serving LP64 64 \
  scheduler_gc_handoff scheduler.cc "I2: a requested collection is being served exactly when one was started and has not finished" \
  $'  gc_request_serving_ = true;\n' "" \
  "${SCHEDULER_GC_HANDOFF_SERVE[@]}"
# A serve doesn't count its start.
spawn sched_mc_mutant "scheduler_gc_handoff scheduler-gc-handoff LP64 64" scheduler-gc-handoff-64 scheduler-gc-handoff-serve-no-started LP64 64 \
  scheduler_gc_handoff scheduler.cc "U: a scheduler thread serves only a collection that a waiting thread requested" \
  $'  gc_requests_started_++;\n  bool collected;' "  bool collected;" \
  "${SCHEDULER_GC_HANDOFF_SERVE[@]}"
# A serve that collected nothing counts from a stale count.
spawn sched_mc_mutant "scheduler_gc_handoff scheduler-gc-handoff LP64 64" scheduler-gc-handoff-64 scheduler-gc-handoff-serve-seen-ahead LP64 64 \
  scheduler_gc_handoff scheduler.cc "P5: a requester returns true only after a collection that started after its request finished" \
  "  uint32 seen = gc_cross_collections_finished_;" "  uint32 seen = gc_cross_collections_finished_ - 1;" \
  "${SCHEDULER_GC_HANDOFF_SERVE[@]}"
# A serve reads the count after gc() (before the review's F5): it may wait for
# a second collection.
spawn sched_mc_mutant "scheduler_gc_handoff scheduler-gc-handoff LP64 64" scheduler-gc-handoff-64 scheduler-gc-handoff-serve-seen-late LP64 64 \
  scheduler_gc_handoff scheduler.cc "B3: the serving thread doesn't wait once a collection released the barrier since its serve began" \
  "    while (gc_cross_processes_ && gc_cross_collections_finished_ == seen) {" $'    seen = gc_cross_collections_finished_;\n    while (gc_cross_processes_ && gc_cross_collections_finished_ == seen) {' \
  "${SCHEDULER_GC_HANDOFF_SERVE[@]}"
# The review's M1 on the code before F5: the serve waits while the barrier is
# free.
spawn sched_mc_mutant "scheduler_gc_handoff scheduler-gc-handoff LP64 64" scheduler-gc-handoff-64 scheduler-gc-handoff-serve-wait-free-late LP64 64 \
  scheduler_gc_handoff scheduler.cc "L: the serving thread waits only while a collection holds the barrier" \
  "    while (gc_cross_processes_ && gc_cross_collections_finished_ == seen) {" $'    seen = gc_cross_collections_finished_;\n    while (gc_cross_collections_finished_ == seen) {' \
  "${SCHEDULER_GC_HANDOFF_SERVE[@]}"
# A serve waits until the barrier is free, through later collections.
spawn sched_mc_mutant "scheduler_gc_handoff scheduler-gc-handoff LP64 64" scheduler-gc-handoff-64 scheduler-gc-handoff-serve-wait-any LP64 64 \
  scheduler_gc_handoff scheduler.cc "B3: the serving thread doesn't wait once a collection released the barrier since its serve began" \
  "    while (gc_cross_processes_ && gc_cross_collections_finished_ == seen) {" "    while (gc_cross_processes_) {" \
  "${SCHEDULER_GC_HANDOFF_SERVE[@]}"
# A serve waits once (the review's M3): a spurious wake-up ends it.
spawn sched_mc_mutant "scheduler_gc_handoff scheduler-gc-handoff LP64 64" scheduler-gc-handoff-64 scheduler-gc-handoff-serve-wait-once LP64 64 \
  scheduler_gc_handoff scheduler.cc "P5: a requester returns true only after a collection that started after its request finished" \
  "    while (gc_cross_processes_ && gc_cross_collections_finished_ == seen) {" "    if (gc_cross_processes_ && gc_cross_collections_finished_ == seen) {" \
  "${SCHEDULER_GC_HANDOFF_SERVE[@]}"
# A serve doesn't unmark itself.
spawn sched_mc_mutant "scheduler_gc_handoff scheduler-gc-handoff LP64 64" scheduler-gc-handoff-64 scheduler-gc-handoff-serve-serving-stays LP64 64 \
  scheduler_gc_handoff scheduler.cc "I2: a requested collection is being served exactly when one was started and has not finished" \
  $'  gc_request_serving_ = false;\n  gc_requests_finished_++;' "  gc_requests_finished_++;" \
  "${SCHEDULER_GC_HANDOFF_SERVE[@]}"
# A serve doesn't count its end.
spawn sched_mc_mutant "scheduler_gc_handoff scheduler-gc-handoff LP64 64" scheduler-gc-handoff-64 scheduler-gc-handoff-serve-no-finished LP64 64 \
  scheduler_gc_handoff scheduler.cc "I2: a requested collection is being served exactly when one was started and has not finished" \
  $'  gc_requests_finished_++;\n  OS::signal_all(gc_condition_);\n}' $'  OS::signal_all(gc_condition_);\n}' \
  "${SCHEDULER_GC_HANDOFF_SERVE[@]}"
# The loop serves without a pending request.
spawn sched_mc_mutant "scheduler_gc_handoff scheduler-gc-handoff LP64 64" scheduler-gc-handoff-64 scheduler-gc-handoff-serve-unrequested LP64 64 \
  scheduler_gc_handoff scheduler.cc "U: a scheduler thread serves only a collection that a waiting thread requested" \
  "    if (gc_request_pending_ && !gc_request_serving_) {" "    if (!gc_request_serving_) {" \
  "${SCHEDULER_GC_HANDOFF_SERVE[@]}"
# The loop's turn goes on after a serve.
spawn sched_mc_mutant "scheduler_gc_handoff scheduler-gc-handoff LP64 64" scheduler-gc-handoff-64 scheduler-gc-handoff-serve-no-continue LP64 64 \
  scheduler_gc_handoff scheduler.cc "I3: a taken request waits for the collection being served" \
  $'      serve_gc_request(locker);\n      continue;' "      serve_gc_request(locker);" \
  "${SCHEDULER_GC_HANDOFF_SERVE[@]}"
# terminate_execution doesn't wake the requesters.
spawn sched_mc_mutant "scheduler_gc_handoff scheduler-gc-handoff-steps LP64 64" scheduler-gc-handoff-steps-64 scheduler-gc-handoff-terminate-silent LP64 64 \
  scheduler_gc_handoff scheduler.cc "E: a requester waiting at exit is woken when the scheduler threads stop serving" \
  $'  // may hold a lock that a scheduler thread waits for.\n  OS::signal_all(gc_condition_);' "  // may hold a lock that a scheduler thread waits for." \
  "${SCHEDULER_GC_HANDOFF_STEPS[@]}"
# A request posted during a serve counts the serve under way as its own
# (the relaxed ticket): with a second serve, the requester returns when
# the first one finishes.
spawn sched_mc_mutant "scheduler_gc_handoff scheduler-gc-handoff-second LP64 64" scheduler-gc-handoff-second-64 scheduler-gc-handoff-second-ticket-started LP64 64 \
  scheduler_gc_handoff scheduler.cc "P5: a requester returns true only after a collection that started after its request finished" \
  "  hand_off->ticket = gc_requests_started_ + 1;" "  hand_off->ticket = gc_requests_started_;" \
  "${SCHEDULER_GC_HANDOFF_SECOND[@]}"
