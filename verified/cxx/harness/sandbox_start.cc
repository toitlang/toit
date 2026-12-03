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

// The start mark (Process::sandbox_start_check, src/process.cc): the check
// programs_registry.spawn and snapshot.launch make before they start a
// sandboxed container (docs/sandbox-policy.md, "Quotas": the three levels of
// the free system heap; docs/sandbox-guarantee.md, "The start mark").
//
// THE PROPERTY, for every value of the floor settings and of the free system
// heap the VM reads (run.sh: sandbox-start/LP64, /ILP32, /ILP32-4k,
// /ILP32-abi with the hosts' -X flags and simulated system heap;
// /ILP32-esp32 with the firmware's Kconfig values and heap_caps count), with
//   floor    = Process::sandbox_heap_floor()      (bytes, >= 0)
//   headroom = Process::sandbox_growth_headroom()
//   start    = Process::sandbox_start_bytes()
//   free     = the free system heap the call read (Process::system_free_bytes:
//              host max(0, -Xsandbox_system_heap - the simulated count),
//              device heap_caps_get_free_size(MALLOC_CAP_8BIT) as a word)
//   delay    = the restart damper's delay for the program at the time read
// all of them sums as mathematical integers (no wrapping):
//   (S1) the verdict is SANDBOX_START_ALLOWED exactly when floor = 0, or
//        delay = 0 and free >= floor + headroom + start;
//   (S2) SANDBOX_START_DELAYED exactly when floor > 0 and delay > 0;
//   (S3) SANDBOX_START_SHORT_OF_MEMORY exactly when floor > 0, delay = 0 and
//        free < floor + headroom + start;
//   (S4) the call changes no state: the simulated count, the flags, the
//        restart damper's entries; the process mutex it takes is released;
//   (S5) it reads the free system heap once when there is a floor, never
//        when there is none (the device: exactly that many heap_caps calls),
//        and every arithmetic operation is defined (--overflow-check).
// The callers start a sandboxed container only after ALLOWED and allocate
// nothing before the check (src/primitive_programs_registry.cc,
// src/resources/primitive_snapshot.cc); trusted containers (a policy
// description PrimitivePolicy::describes_untrusted refuses) are not checked.
// The callers are not part of this job.
//
// Hypotheses: on the hosts the flag values are any int (negative ones
// included: the floor settings clamp them at 0) and the simulated count of
// the system heap is >= 0 (a sum of heap and message bytes). The device:
// H-KCFG and H-CAPS (device_esp32.h). Every configuration: H-TIME, the
// monotonic clock reads a value in [0, 2^62] (below); the damper holds one
// entry for the program (any streak its note_failed_run can give, 0 to
// MAX_STREAK, and an end time it read from that clock), in any slot, or
// none.

#include "prelude.h"
#ifdef CXXV_ESP32_CONFIG
#include "device_esp32.h"
#endif
#define private public
#define protected public
#include "process.cc"
#undef protected
#undef private

using namespace toit;

extern Mutex process_mutex_model;
Mutex* OS::process_mutex_ = &process_mutex_model;
static unsigned acquisitions;
static bool held;

void Locker::enter() {
  CXXV_ASSERT(!held && mutex() == &process_mutex_model, "enter the process mutex");
  held = true;
  ++acquisitions;
}

void Locker::leave() {
  CXXV_ASSERT(held && mutex() == &process_mutex_model, "release the process mutex");
  held = false;
}

static unsigned time_reads;
static int64 time_read;

// H-TIME: the monotonic clock (microseconds since the VM's first reading,
// os.h) reads a value in [0, 2^62] (146,000 years).
int64 OS::get_monotonic_time() {
  // The check's one clock reading is the argument of the restart damper's
  // read (SandboxRestartDamper::delay_us, an inline member the harness
  // cannot replace): taken under the process mutex, as the damper's entries
  // must be (the restart path writes them under it). Before (mutation
  // coverage, 2026-12-03), only the acquisitions were counted: a lock scope
  // closed before the damper read was not seen.
  CXXV_ASSERT(held, "read the restart damper under the process mutex");
  ++time_reads;
  time_read = nondet_int64();
  CXXV_ASSUME(0 <= time_read && time_read <= INT64_MAX / 2);
  return time_read;
}

int main() {
  static_assert(WORD_BIT_SIZE == CXXV_WORD_BITS, "word width");
  static_assert(SANDBOX_SUPPORTED, "a VM with sandboxes");
  uint8 program_id[16];
  for (int i = 0; i < 16; i++) program_id[i] = nondet_uchar();
  bool report = nondet_bool();

  // The restart damper: an entry for the program (any streak and end time)
  // or none.
  SandboxRestartDamper::Entry& entry = sandbox_restart_damper.entries_[nondet_int() & 7];
  bool has_entry = nondet_bool();
  if (has_entry) {
    entry.used = true;
    for (int i = 0; i < 16; i++) entry.id[i] = program_id[i];
    entry.streak = nondet_int();
    entry.last_end_us = nondet_int64();
    CXXV_ASSUME(0 <= entry.streak && entry.streak <= SandboxRestartDamper::MAX_STREAK);
    CXXV_ASSUME(entry.last_end_us >= 0 && entry.last_end_us <= INT64_MAX / 2);
  }
  SandboxRestartDamper damper_before = sandbox_restart_damper;

  int64 floor, headroom, start;
#ifdef CXXV_ESP32_CONFIG
  cxxv_esp32_setup();
  floor = static_cast<int64>(cxxv_sandbox_heap_floor_kb) * KB;
  headroom = static_cast<int64>(cxxv_sandbox_growth_headroom_kb) * KB;
  start = static_cast<int64>(cxxv_sandbox_start_kb) * KB;
  unsigned reads_before = cxxv_free_reads;
#else
  // The hosts: the -X flags (any int) and the simulated system heap.
  int floor_flag = nondet_int(), headroom_flag = nondet_int(), start_flag = nondet_int();
  int system_heap = nondet_int();
  // The simulated count is a sum of counted heap and message bytes: >= 0
  // (as in mailbox_delivery.cc).
  word simulated = nondet_word();
  CXXV_ASSUME(simulated >= 0);
  Flags::sandbox_heap_floor = floor_flag;
  Flags::sandbox_growth_headroom = headroom_flag;
  Flags::sandbox_start_bytes = start_flag;
  Flags::sandbox_system_heap = system_heap;
  simulated_sandbox_bytes = simulated;
  floor = floor_flag > 0 ? floor_flag : 0;
  headroom = headroom_flag > 0 ? headroom_flag : 0;
  start = start_flag > 0 ? start_flag : 0;
  int64 free = simulated >= system_heap ? 0 : static_cast<int64>(system_heap) - simulated;
#endif

  Process::SandboxStart verdict = Process::sandbox_start_check(program_id, report);

#ifdef CXXV_ESP32_CONFIG
  CXXV_ASSERT(cxxv_free_reads == reads_before + (floor > 0 ? 1 : 0),
              "the start check reads the free system heap once when there is a floor, else never");
  int64 free = cxxv_last_free_read;
#else
  CXXV_ASSERT(Flags::sandbox_heap_floor == floor_flag && Flags::sandbox_growth_headroom == headroom_flag &&
              Flags::sandbox_start_bytes == start_flag && Flags::sandbox_system_heap == system_heap &&
              simulated_sandbox_bytes.load() == simulated,
              "the start check changes no state");
#endif
  CXXV_ASSERT(memcmp(&sandbox_restart_damper, &damper_before, sizeof(SandboxRestartDamper)) == 0 &&
              !held && acquisitions == (floor > 0 ? 1u : 0u) && time_reads == (floor > 0 ? 1u : 0u),
              "the start check changes no state");

  // The damper's delay at the time read (SandboxRestartDamper::delay_us,
  // restated).
  int64 delay = 0;
  if (floor > 0 && has_entry && entry.streak > 0) {
    int64 wait = SandboxRestartDamper::BASE_DELAY_US << (entry.streak - 1);
    if (wait > SandboxRestartDamper::MAX_DELAY_US) wait = SandboxRestartDamper::MAX_DELAY_US;
    int64 until = entry.last_end_us + wait;
    delay = until > time_read ? until - time_read : 0;
  }
  // The sums as mathematical integers: each term is below 2^31.
  bool room = free >= floor + headroom + start;
  // (S2 first: a counterexample with a delay ends here, one without it at
  // S1, so each mutant's expected message is the same in every run.)
  CXXV_ASSERT((verdict == Process::SANDBOX_START_DELAYED) == (floor > 0 && delay > 0),
              "a start is delayed exactly while its program waits for its restart");
  CXXV_ASSERT((verdict == Process::SANDBOX_START_ALLOWED) == (floor == 0 || (delay == 0 && room)),
              "a sandbox starts exactly when the free system heap keeps the floor, the growth headroom and the start bytes");
  CXXV_ASSERT((verdict == Process::SANDBOX_START_SHORT_OF_MEMORY) == (floor > 0 && delay == 0 && !room),
              "a start is short of memory exactly when the free system heap is below the start mark");
  return 0;
}
