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

#include "linked.h"
#include "interpreter_v2.h"
#include "method_entries.h"
#include "out_of_memory.h"
#include "primitive_policy.h"
#include "process.h"
#include "top.h"

namespace toit {

class MailboxBudget;
class ProcessGroup;

// The scheduler has a linked list of groups, manipulated under the
// scheduler lock.
typedef DoubleLinkedList<ProcessGroup> ProcessGroupList;

class ProcessGroup : public ProcessGroupList::Element {
 public:
  ~ProcessGroup();

  // Creates a process group with the given policy. If the policy is owned
  // (see PrimitivePolicy::is_owned) the group takes it over, also when the
  // creation fails. A format-2 program's group runs [v2_methods] (taken
  // over, also on failure): the method table the launch verified. Without
  // one, the table is decoded here (trusted programs).
  static ProcessGroup* create(int id, Program* program, AlignedMemoryBase* memory = null,
                              const PrimitivePolicy* policy = PrimitivePolicy::trusted(),
                              V2MethodTable* v2_methods = null);

  int id() const { return id_; }
  Program* program() const { return program_; }

  // The policy of the group. It is immutable and shared by all processes in
  // the group, including the ones spawned from inside the group.
  const PrimitivePolicy* policy() const { return policy_; }

  // The allowed-target set: process ids that processes of a group with a
  // messaging-restricted policy may send to, in addition to the system
  // process and their own group. Grants are issued by the system process
  // (service discovery) and by the scheduler when a process of this group
  // receives an RPC request (so it can reply). The set holds at most
  // max_send_grants pids; grants are never evicted. grant_send_to returns
  // false if the pid is not in the set and the set is full. Must be called
  // with the scheduler lock held.
  bool may_send_to(int pid) const;
  bool grant_send_to(int pid);

  // The number of processes in the group. Must be called with the scheduler
  // lock held.
  word process_count();

  // The legal method entries of the program (null if there is no program).
  const MethodEntryTable* method_entries() const { return method_entries_; }

  // The method table of a format-2 program (null otherwise).
  const V2MethodTable* v2_methods() const { return v2_methods_; }

  Process* lookup(int process_id);
  void add(Process* process);

  // Both calls hold the scheduler lock. Keep the group alive across the
  // unlocked process destructor. Finish returns true when it can be deleted.
  void begin_process_teardown(Process* process);
  bool finish_process_teardown();

  ProcessListFromProcessGroup& processes() { return processes_; }

  // The rate limit of the group's out-of-memory reports. Must be used with
  // the scheduler lock held.
  OutOfMemoryReportLimiter* out_of_memory_report_limiter() { return &out_of_memory_report_limiter_; }

  // Sender-attributed outbound mailbox budget for messaging-restricted groups.
  MailboxBudget* outbound_budget() const { return outbound_budget_; }

 private:
  const int id_;
  Program* const program_;

  // If the process groups owns memory, it is automatically deleted
  // when the process group goes away.
  AlignedMemoryBase* const memory_;

  MethodEntryTable* method_entries_ = null;
  V2MethodTable* v2_methods_ = null;

  ProcessListFromProcessGroup processes_;
  uword pending_teardowns_ = 0;

  const PrimitivePolicy* const policy_;

  // The granted target pids. Allocated on the first grant.
  int* grants_ = null;
  word grants_count_ = 0;

  OutOfMemoryReportLimiter out_of_memory_report_limiter_;
  MailboxBudget* outbound_budget_ = null;

  ProcessGroup(int id, Program* program, AlignedMemoryBase* memory, const PrimitivePolicy* policy);

  friend class Scheduler;
};

} // namespace toit
