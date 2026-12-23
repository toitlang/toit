# Copyright (C) 2026 Toit contributors.
#
# The model-checker jobs of run.sh that need more than the defaults
# (sourced by run.sh; see the README, "Two tiers"):
#   slow NAME/ABI CAP-GB TIMEOUT-S
# a job of the slow tier (run.sh --slow), which the fast tier (the gate)
# does not run. The tier rule (2026-11-28): a job is in the slow tier when
# its CPU time alone exceeds a quarter of the fast tier's timeout (150 of
# 600 s), so that every fast job has four times its own time as margin.
# Timeouts are CPU time (run.sh mc_run; the wall clock only bounds a job at
# four times that), so a loaded machine makes the gate slower instead of
# making a job a no-verdict; the gate still fails on any no-verdict of the
# tier it runs. The times: verified/tools/mc_times.sh over the timing
# tables (the gate logs' copies and the work directories), and the
# candidates run alone (opentoit-sandbox-artifacts/gate-hardening/
# fast-tier/). Entries before 2026-11-28 followed the README's slow-tier
# table (more than 90 s of wall time then). CAP-GB is its memory cap
# (ulimit -v on the virtual size, about 1.5 times the measured peak, at
# least 3) and what it holds of the memory budget while it runs; TIMEOUT-S
# its timeout (4 times the measured time, at least 30 minutes).
#   known_noverdict NAME/ABI REASON
# a slow job known not to finish: the slow tier prints NOVERDICT for it
# without running it (RUN_KNOWN_NOVERDICT=1 runs it with a 40 GB cap).
#   fast_cap NAME/ABI CAP-GB
# a job of the fast tier that needs a larger cap than RUN_FAST_MEM (4 GB).
#   device_pages NAME
# the family NAME (a cpp_equivalence job) runs its ILP32 job once more with
# the devices' 4 KB pages, as NAME/ILP32-4k (-DTOIT_HOST_SMALL_PAGES), in the
# tier of NAME/ILP32-4k (a `slow` entry for it, else the fast tier).
#   device_abi NAME
# the same with the devices' data layout and char, as NAME/ILP32-abi.
#   device_esp32 NAME
# the same in the ESP32 configuration, as NAME/ILP32-esp32 (run.sh
# ESP32_CONFIG; the harness includes device_esp32.h).

# The families whose code under test or property depends on the page size
# (branch audit/device-config-coverage, device-mc-check.sh: the code
# reachable from the harness's main compiles to other instructions with 4 KB
# pages) and that had no run with the devices' page size. The heap-quota
# jobs have their ILP32-4k variants written out in run.sh; the families with
# a TOIT_FREERTOS variant (initial-task-capacity-freertos,
# gc-chunk-lifecycle-freertos, the gc-metadata-layout ESP32 and EC618 ones)
# have 4 KB pages there; the hosts' OS layer (gc-heap-reservation,
# gc-host-pages, gc-page-fragmentation, gc-page-update) and the hosts'
# snapshot reader (snapshot-bytecode-slice, snapshot-image-layout) are not
# compiled for the devices (device-coverage.txt).
device_pages boxed-allocation
device_pages byte-array-initialization
device_pages core-entry
device_pages core-entry-checked
device_pages external-accounting
device_pages finalizer-queue
device_pages fresh-stack
device_pages gc-callable-finalizer
device_pages gc-chunk-insert
device_pages gc-collection-phases
device_pages gc-compacted-chunk-tails
device_pages gc-compaction-destinations
device_pages gc-compaction-live-visit
device_pages gc-compaction-sentinel
device_pages gc-compaction-switch
device_pages gc-compaction-visit-switch
device_pages gc-current-task
device_pages gc-mark-all
device_pages gc-mark-all-aligned
device_pages gc-metadata-access
device_pages gc-metadata-commit
device_pages gc-page-type
device_pages gc-process-epoch
device_pages gc-process-roots
device_pages gc-promotion-capacity
device_pages gc-scavenge-phases
device_pages gc-scavenge-start
device_pages gc-spare-exchange
device_pages gc-spare-lifecycle
device_pages instance-allocation
device_pages internal-string-allocation
device_pages old-chunk-expansion
device_pages old-chunk-install
device_pages old-space-retry
device_pages process-blob-allocation
device_pages stack-records
device_pages task-id-exhaustion
# The split-promotion glue (mc-mutants/gen-split.sh; verified/gc/DENSE.md):
# compiled into the experimental device build too, so its ILP32 jobs run
# again with the devices' 4 KB pages.
device_pages gen-glue-split
device_pages gen-glue-split-keep
device_pages gen-glue-split-set-cards

# The families whose code under test or property depends on the devices'
# ABI (branch audit/device-abi-layout, device-mc-check.sh: the code
# reachable from the harness's main compiles otherwise with 8-aligned 64-bit
# struct members or with unsigned char), and the snapshots' own job.
device_abi snapshot-reach
# Snapshots of the caller process (the oom_clean and ro_kept clauses) and
# the processes, schedulers and messages these jobs build (Process holds
# int64 and uint64 members, Process::HeapStats, PolicyQuotas,
# Scheduler::ExitState too).
device_abi encode-error-body
device_abi event-monitor-lifetime
device_abi event-notifiers
device_abi heap-quota-run
# The proved collector's configuration (branch proofs/heap-bound-device):
# the page pool's knob record has a 64-bit member (src/rust_pool_knobs.h).
device_abi heap-quota-rust-grow
device_abi heap-quota-rust-external
device_abi heap-quota-rust-step
device_abi heap-quota-rust-gen-grow
device_abi mailbox-delivery
device_abi mailbox-quota-notice
device_abi mailbox-quota-run
device_abi mailbox-quota-step
device_abi prepare-process-v2
device_abi process-send-body
device_abi program-heap-native
device_abi scheduler-delivery
device_abi scheduler-gc-barrier
device_abi scheduler-gc-ownership
device_abi scheduler-gc-scan
device_abi scheduler-notify
device_abi scheduler-spawn
device_abi scheduler-target-queue
device_abi scheduler-teardown
device_abi scheduler-worker-handoff
# The collection hand-off (common code, the same on the devices): its
# Scheduler and its steps' record hold int64 members.
device_abi scheduler-gc-handoff
device_abi scheduler-gc-handoff-steps
device_abi task-new
device_abi task-transfer
device_abi timer-arm
device_abi timer-arm-deadline
device_abi timer-create
device_abi timer-delete
device_abi timer-init
# The FFI context (toit_v2_context: its int64 result_value) the harness
# clears with sizeof, and the plain-char tests of the environment.
device_abi core-entry
device_abi core-entry-checked
# The harness's records of the encoded values (an int64 member), and an
# expected tag computed as a char.
device_abi encoder-collections
device_abi encoder-scalar
# The page half of the collection (mc-mutants/gc-rebuild.sh): the heap's
# structs hold 64-bit members (device-mc-check.sh: abi); all three families.
device_abi gc-rebuild
device_abi gc-rebuild-empty
device_abi gc-rebuild-two

# The families whose code under test compiles otherwise with the firmware's
# compile command only in the sandbox heap floor (the Kconfig floor, growth
# headroom and start reserve, heap_caps_get_free_size, no simulated system
# heap: device-mc-check.sh's branches) and that were "reviewed" in
# device-coverage.txt (the floor only refuses): their runs in the ESP32
# configuration instead (branch proofs/audit-leftovers). The harnesses that
# set the hosts' floor flags leave them out there; the others (floor 0 on
# the hosts) get the symbolic Kconfig floor, so the floor's refusals happen
# in these runs. heap-quota-grow, -external and -run (the heap_quota
# wrapper) have their ILP32-esp32 jobs written out in run.sh.
device_esp32 event-monitor-lifetime
device_esp32 gc-process-epoch
device_esp32 gc-rebuild
device_esp32 gc-rebuild-empty
device_esp32 gc-rebuild-two
device_esp32 mailbox-quota-notice
device_esp32 mailbox-quota-run
device_esp32 mailbox-quota-step
device_esp32 mailbox-removal
device_esp32 process-blob-allocation
device_esp32 process-send-body
device_esp32 scheduler-delivery
device_esp32 scheduler-gc-scan
device_esp32 scheduler-notify
device_esp32 scheduler-teardown
device_esp32 scheduler-worker-handoff
# The trace encoders and core.encode_error (device-coverage.txt had them
# "reviewed": the property parametric in the macros): the devices'
# TOIT_FREERTOS values, the 40-frame trace cap (MAX_NUMBER_OF_STACK_FRAMES,
# src/encoder.cc) and the 2 KB native buffer (STACK_ENCODING_BUFFER_SIZE,
# src/primitive_core.cc), instead of the hosts' 100 frames and 16 KB.
# (encode-error-body: primitive_core.cc needs ESP-IDF and FreeRTOS in the
# ESP32 configuration; its device value runs as
# encode-error-body-device-buffer/ILP32-abi, run.sh.)
device_esp32 encode-trace-array
device_esp32 encode-trace-byte-array
device_esp32 encode-trace-error-body
device_esp32 encode-trace-format1
device_esp32 encode-trace-frame-step
device_esp32 encode-trace-instance
device_esp32 encode-trace-scalar
device_esp32 encode-trace-stack
device_esp32 encode-trace-string
device_esp32 encode-trace-task

fast_cap encoder-handoff/LP64 12
fast_cap scheduler-notify/LP64 11
fast_cap ipc-byte-array-visit/ILP32 6
fast_cap scheduler-worker-handoff/LP64 6
fast_cap scheduler-target-queue/LP64 5
# The page half's empty heap at LP64 (mc-mutants/gc-rebuild.sh): peak 3.1 GB
# resident, 4.0 GB virtual; its mutant ran out of memory at 4 GB.
fast_cap gc-rebuild-empty/LP64 6
fast_cap gc-rebuild-empty-sentinel/LP64 6
# The scavenge family's mutants at LP64 (mc-mutants/heap-quota-gc.sh): Bitwuzla
# ran out of memory at 4 GB after about 60 s CPU (2026-12-09).
fast_cap heap-quota-gc-spare-lost/LP64 8
fast_cap heap-quota-gc-refund-sign/LP64 8
# 2026-11-29: out of memory at 4 GB; about 5 GB virtual alone.
fast_cap encode-trace-stack/LP64 7
# 2026-12-01 (branch fix/receive-quota): out of memory at 4 GB, peak 4.08 GB
# virtual (3.81 before; the harness includes messaging.h and process.h, which grew).
fast_cap encode-trace-writes-instance/LP64 6
# 2026-12-02 (branch fix/receive-quota-ilp32): the base case's harness with
# 4 KB pages, peak 3.1 to 3.4 GB virtual.
fast_cap heap-quota-slack/ILP32-4k 5
fast_cap heap-quota-run-pending/ILP32-4k 5
fast_cap heap-quota-run-first-limit/ILP32-4k 5
# 2026-12-02 (branch audit/device-config-coverage), the ESP32 configuration
# (ILP32-esp32), CPU alone at load 7 to 9: heap-quota-floor-external 108 to
# 137 s (peak 1.4 GB virtual), its mutants 24 to 48 s, heap-quota-floor-grow
# 8 s, mailbox-delivery 7 s: fast. popcount-xtensa 57 to 63 s (Boolector):
# fast. The ILP32-4k variants of the device_pages families below: as their
# ILP32 jobs or faster (2 to 37 s).

slow allocate-task/ILP32                         3  1800
slow allocate-task/LP64                          4  1800
slow encoder-collections/LP64                    4  1800
# 2026-11-29: 291 s CPU in run.sh, peak 3.9 GB virtual (ILP32: 71 s, fast);
# the program snapshot is most of it (83 s without, run alone).
slow encode-trace-instance/LP64                  6  1800
# 2026-11-30: 368 s CPU in run.sh --slow, peak 3.0 GB virtual (ILP32: 43 s, fast); the
# inductive step mailbox-quota-step/LP64 (about 30 s) stays fast.
slow mailbox-quota-run/LP64                      5  1800
# 2026-12-01 (branch proofs/heap-accounting), CPU alone (build/tmp/mc.sh,
# the same ESBMC command): the heap accounting jobs above 150 s. Fast:
# grow ILP32 48 s, external ILP32 100 s, refund 5-11 s, limit 6-25 s,
# receive-admitted ILP32 137 s, floor-grow LP64 46 s, slack ILP32 84 s.
# grow LP64 482 s.
slow heap-quota-grow/LP64                        4  1980
# external LP64 413 s; floor-external LP64 954 s.
slow heap-quota-external/LP64                    4  1800
slow heap-quota-floor-external/LP64              4  3900
# receive-admitted LP64 151 s; since branch fix/receive-quota (the real
# admission, no hypothesis H-RECV; 2026-12-01, run.sh at load 31-43, CPU)
# LP64 408 s, ILP32 335 s: both slow.
slow heap-quota-receive-admitted/LP64            4  1800
slow heap-quota-receive-admitted/ILP32           4  1800
# run ILP32 178 s, LP64 835 s (out of memory at 4 GB). Since branch
# fix/receive-quota (the first limit is the symbolic pending limit, the
# receipt's real admission): ILP32 361 s CPU (load 37), LP64 out of CPU
# time at 3600 s (load 21) and 2548 s solver time on 8 cores shared with
# ctest; 2078 s CPU in run.sh --slow at load 43: timeout about 4 times that.
slow heap-quota-run/ILP32                        4  1800
slow heap-quota-run/LP64                         8  10800
# floor-grow ILP32 355 s, floor-external ILP32 200 s.
slow heap-quota-floor-grow/ILP32                 4  1800
slow heap-quota-floor-external/ILP32             4  1800
# The devices' 4 KB pages (ILP32-4k, branch fix/receive-quota-ilp32; run.sh
# at load about 10, CPU): receive-admitted 159 s (peak 1.0 GB virtual), run
# 212 s (3.4 GB): slow. Fast: floor-external 126 s, slack 117 s, the run
# mutants 87 and 91 s, the others below 60 s.
slow heap-quota-receive-admitted/ILP32-4k        3  1800
slow heap-quota-run/ILP32-4k                     6  1800
# The base case's harness under a property that fails, LP64: the slack's
# witness and the base-case mutant (as heap-quota-run/LP64).
slow heap-quota-slack/LP64                       8  3600
slow heap-quota-run-pending/LP64                 8  3600
slow heap-quota-run-first-limit/LP64             8  3600
# The external step's mutant, LP64: 119 to 379 s before its violation (ILP32 24 s).
slow heap-quota-external-past-limit/LP64         4  1800
# The proved collector's configuration (branch proofs/heap-bound, harness
# heap_quota_rust): the external step, ILP32 337 s CPU alone (the default
# build's external step: 100 s); the other widths as slow or slower.
# heap-quota-rust-external/LP64: no verdict in 3600 s CPU (2026-12-03, Bitwuzla still solving; peak 3.3 GB
# virtual). Its code under test is the default build's external allocation
# (heap-quota-external/LP64, verified) with the header from the copying
# space (heap-quota-rust-grow/LP64, verified); the external step itself is
# verified at ILP32, ILP32-4k and ILP32-esp32; its two mutants are killed at
# LP64 too.
known_noverdict heap-quota-rust-external/LP64 "no verdict in 3600 s CPU (Bitwuzla); verified at the four 32-bit configurations (ILP32, -4k, -esp32, -abi)"
slow heap-quota-rust-external/ILP32              4  1800
slow heap-quota-rust-external/ILP32-4k           4  1800
slow heap-quota-rust-external/ILP32-esp32        4  1800
slow heap-quota-rust-external/ILP32-abi          4  1800
# Its mutant at LP64: 644 s CPU without a verdict at load 34 (fast tier cap 600 s).
slow heap-quota-rust-failed-external-charge/LP64 4  1800
# The default build's collection (mc-mutants/heap-quota-gc.sh, branch
# proofs/h-gc-default), CPU alone at load about 8 (2026-12-09): old-grow
# ILP32 203 s, scavenge ILP32 195 s (peak about 2 GB), old LP64 154 s;
# old ILP32 57 s:
# fast.
slow heap-quota-gc-old/LP64                      6  1800
slow heap-quota-gc-old-grow/LP64                 6  3600
slow heap-quota-gc-old-grow/ILP32                4  1800
slow heap-quota-gc-old-grow/ILP32-4k             4  1800
slow heap-quota-gc-scavenge/LP64                 6  3600
slow heap-quota-gc-scavenge/ILP32                4  1800
slow heap-quota-gc-scavenge/ILP32-4k             4  1800
slow heap-quota-gc-freertos/ILP32                4  1800
# 2026-11-29: 350 s CPU in run.sh (peak 4.6 GB virtual); ILP32 44 s, fast.
slow encode-trace-format1/LP64                   7  1800
slow event-notifiers/LP64                        3  1800
slow external-accounting-threads/ILP32           3  1800
slow external-accounting-threads/LP64            3  1800
slow external-blob-allocation/ILP32              3  1800
slow external-blob-allocation/LP64               3  1980
slow finalizer-queue/LP64                        4  1800
slow free-list-selection/ILP32                  15  7080
slow gc-compaction-fix-roots/ILP32               3  1800
slow gc-compaction-fix-roots/LP64                4  5340
slow gc-compaction-last-fit/LP64                 3  1800
# 2026-11-29: 6367 s, CPU 6771 s at load 61 (259 properties; 1429 s on
# 2026-11-23); out of CPU time at 5760 s in the ILP32 slow tier of fbb327f0b.
slow gc-compaction-overhang/ILP32                5  27100
slow gc-ec618-reclaim/ILP32 3 1800
slow gc-ec618-stats/ILP32 3 1800
slow gc-external-finalizer-raw/LP64              5  1800
slow gc-external-finalizer-string_buffer/LP64    5  1800
slow gc-metadata-commit/LP64                     3  3240
slow gc-metadata-layout-ec618/ILP32              3  2040
slow gc-metadata-layout-esp32/ILP32              3  4200
slow gc-metadata-layout/ILP32                    3  1800
slow gc-remembered-card/LP64                     3  2100
# 2026-11-29: 2144 s, CPU 2401 s at load 26 (291 properties; 165 s on
# 2026-11-23 and 90 s on 11-25: some change since, probably format 3's stack
# records, made it 15 times slower); out of CPU time at 1800 s in the ILP32
# slow tier of fbb327f0b.
slow gc-scavenge-alias/ILP32                     3  9600
slow gc-scavenge-alias/LP64                      3  2280
slow gc-scavenge-graph/ILP32                     3  1800
slow gc-scavenge-graph/LP64                      4  1800
slow gc-stack-shrink/ILP32                       3  1800
slow gc-stack-shrink/LP64                        4  1860
slow ipc-fixed-scalar/LP64                       5  1800
slow ipc-byte-array-visit/LP64                    22  1800
slow ipc-transferred-array/LP64                  5  2820
slow monitor-scavenge-promoted/LP64              3  1800
slow monitor-scavenge-promotion_failed/LP64      3  1800
slow monitor-scavenge-young/LP64                 3  1800
slow process-array-allocation/LP64 3 3600
slow scheduler-notify/ILP32                       24  1800
slow scheduler-spawn/ILP32                       4  1800
slow scheduler-spawn/LP64                        7  2580
# The collection hand-off with larger bounds (2026-12-20, branch
# fix/gc-handoff): ESBMC alone, LP64, at load about 30, a harness without
# the steps after a release: no verdict after 1800 s (killed at that cap,
# 2.4 to 3.1 GB resident). The fast families' shapes: 220 s
# (scheduler-gc-handoff/LP64) and 70 s (-steps). Measured on
# integrate/round-4a (2026-12-23, load 10-30): -long 2088 s, 3.0 GB virtual;
# -two 3025 s, 3.6 GB.
slow scheduler-gc-handoff-long/LP64              5  14400
slow scheduler-gc-handoff-two/LP64               5  14400
slow snapshot-image-layout/LP64                  3  1800
slow task-all-fields/ILP32                       3  1800
slow task-all-fields/LP64                        3  1800
slow task-retry-fields/ILP32                     3  1800
slow task-retry-fields/LP64                      4  2820
slow task-transfer/LP64                          3  1980
# 2026-12-04 (branch gc/generational-stage-e): the card clause's mutant of
# task_transfer: 328 s CPU at LP64 (killed), beyond the fast tier (ILP32:
# 84 s, ILP32-abi: 57 s, fast).
slow card-task-transfer-no-start-barrier/LP64     3  1980
# 2026-11-30: timer-arm with the deadline's words compared (the read-only
# clause): 183 s CPU at LP64, beyond the fast tier (ILP32: 79 s, fast).
slow timer-arm-deadline/LP64                     6  1800
# 2026-11-29 (branch proofs/prims-read-only): out of memory at 5 GB with
# the read-only snapshots (peak 4.8 GB virtual).
slow timer-delete/LP64                           8  1800
slow timer-dispatch/LP64                         9  1800
# No verdict after the attempts of 2026-11-24 (README, "No verdict"): the
# slow tier reports them without running them.
known_noverdict gc-compaction-overhang/LP64 "out of time after 2 h (Bitwuzla, Boolector); see the README, No verdict"
known_noverdict gc-metadata-layout/LP64 "out of time after 3 h (Bitwuzla), 2 h (Boolector); see the README, No verdict"
known_noverdict free-list-selection/LP64 "out of time after 2 h, out of memory at 8-24 GB; see the README, No verdict"
# gc-sweep-chunk with fill_unmarked_words by contract and Boolector
# (2026-11-24), and its mutants (README, "Restructured").
slow gc-sweep-chunk/ILP32                        3  1920
# LP64: about 75 CPU-minutes, 3.9 GB virtual (measured outside run.sh).
slow gc-sweep-chunk/LP64                         6  18000
slow gc-sweep-chunk-uncounted/ILP32              3  1800
# LP64: the expected violation in 1456 s with Boolector, peak 3.14 GB resident
# (2026-11-28, measured outside run.sh on a loaded machine; before: no
# verdict within the fast tier's 600 s).
slow gc-sweep-chunk-uncounted/LP64               5  5900
slow gc-sweep-chunk-no-sentinel/ILP32            3  1800
slow gc-sweep-chunk-no-sentinel/LP64             5  1800
# 121 s alone, 325-330 s inside a gate run, and no verdict within the fast
# tier's 600 s when the machine was loaded (gate of e11f847d, 2026-11-26):
# by the 90 s rule a slow job. Peak 1.5 GB virtual.
slow gc-current-task/LP64 3 1800

# 1,100 s alone on a loaded machine (load 30-58, 2026-11-26), 335 properties,
# peak 0.61 GB resident (1.24 GB virtual); no verdict within the fast tier's
# 600 s in two gate runs that day (b51967f0, 25a01a7d). ILP32 stays fast.
slow byte-array-initialization/LP64 3 4400

# By the tier rule (CPU time alone above 150 s), measured alone (one job at
# a time, 2026-11-28, other work on the machine at load 23-45): wall s, CPU
# s, peak resident / virtual GB. The gate of d0ff833cc failed on the first
# (600.6 s of wall time at load 60-75, under the old wall-clock timeout).
# The others measured alone stay fast: scheduler-notify/LP64 CPU 148 s and
# 20 more between 21 and 125 s (gate-hardening/fast-tier/alone.tsv). After
# the merge of wip/collector-proofs a598374dc (2026-11-29) the rule was
# applied again to the merged job list: no fast job without a measurement
# alone has a recorded time above 60 s since 2026-11-26 but four, measured
# alone at load 11: CPU 53-65 s (old-chunk-expansion/LP64,
# snapshot-image-layout/ILP32, old-chunk-install/LP64, gc-scavenge-start/LP64).
slow gc-external-finalizer-raw/ILP32  3 1800   # 169 s, CPU 187 s, 1.45 / 2.16 GB
slow gc-remembered-card/ILP32         3 1800   # 156 s, CPU 163 s, 0.21 / 0.80 GB
slow gc-compaction-card-rank/LP64     3 1800   # 181 s, CPU 196 s, 0.22 / 0.81 GB
slow gc-ec618-split/ILP32             3 1800   # 251 s, CPU 250 s, 0.89 / 1.01 GB
slow task-transfer/ILP32              3 1800   # 264 s, CPU 196 s, 0.64 / 1.26 GB

# The families of the slow tier whose code depends on the page size (see
# device_pages above): their ILP32-4k variants, in the slow tier with the
# caps of their ILP32 jobs (branch audit/device-config-coverage).
device_pages allocate-task
device_pages external-accounting-threads
device_pages external-blob-allocation
device_pages gc-compaction-fix-roots
device_pages gc-remembered-card
device_pages task-all-fields
device_pages task-retry-fields
slow allocate-task/ILP32-4k                      3  1800
slow external-accounting-threads/ILP32-4k        3  1800
slow external-blob-allocation/ILP32-4k           3  1800
slow gc-compaction-fix-roots/ILP32-4k            3  1800
slow gc-remembered-card/ILP32-4k                 3  1800
slow task-all-fields/ILP32-4k                    3  1800
slow task-retry-fields/ILP32-4k                  3  1800

# The device ABI (ILP32-abi, branch audit/device-abi-layout; device_abi above):
# the variants of the families whose ILP32 jobs are slow, with their caps
# (heap-quota-run with its ILP32-4k cap: ILP32-abi has 4 KB pages too).
slow heap-quota-run/ILP32-abi                    6  1800
slow scheduler-notify/ILP32-abi                  24  1800
slow scheduler-spawn/ILP32-abi                   4  1800
slow task-transfer/ILP32-abi                     3  1800

# The ESP32 configuration (ILP32-esp32, branch proofs/audit-leftovers;
# device_esp32 above): the variants of slow ILP32 jobs, with their caps.
# 2026-12-03 (run.sh --slow, CPU): heap-quota-run 313 s (peak 3.0 GB
# virtual), scheduler-notify 267 s (18.3 GB). The fast ones: 2 to 69 s
# (encode-trace-instance 64 to 69 s, sandbox-start 49 to 69 s).
slow heap-quota-run/ILP32-esp32                  6  1800
slow scheduler-notify/ILP32-esp32                24  1800

# The proved minor collection's glue (mc-mutants/gen.sh, hosts only): the
# node array's job takes 191 s of CPU at LP64 (outside the queue, 4 GB, ESBMC
# 8.6, 2026-12-04), over the fast tier's 150 s; its mutant likewise.
slow gen-glue-nodes/LP64                          6  1800
slow gen-glue-nodes/ILP32                         6  1800
slow gen-glue-nodes-old-kind/LP64                 6  1800
slow gen-glue-nodes-old-kind/ILP32                6  1800
# Acting on the verdicts with a registered callback node (CXXV_NC=1):
# 235 s at LP64 (ESBMC 8.6, 2026-12-09, under load), over the fast tier.
slow gen-glue-apply/LP64                          6  1800

# The whole-heap collection's finalizer nodes (mc-mutants/gc-nodes.sh): the
# array's job (lists of up to 2/2/2 nodes) took 301 s at LP64 and acting on
# the verdicts with 2/1/1 nodes 440 s (ESBMC 8.6, 2026-12-04/08, wall clock
# under load), over the fast tier's 150 s; their mutants likewise. The 1/1/1
# job (gc-nodes) and its mutants stay in the fast tier (137 s). The array's
# jobs ran out of memory at 4 GB (peak 4.0 GB virtual at LP64), the count
# mutant at LP64 at 6 GB too (peak 5.5 GB).
for gc_nodes_abi in LP64 ILP32; do
  slow "gc-nodes-wide/$gc_nodes_abi" 4 1800
  slow "gc-nodes-wide-keep/$gc_nodes_abi" 4 1800
done
slow gc-nodes-array/ILP32                         6  1800
slow gc-nodes-array-fill/ILP32                    6  1800
# With the callable nodes' charge stubbed in the harness both ran out of
# memory at 6 GB at LP64 (peak 5.7 GB virtual when stopped); with the minor
# configuration in the harness (gc/generational-consolidated) as well (peak
# 5.5 GB).
slow gc-nodes-array/LP64                          8  1800
slow gc-nodes-array-fill/LP64                     8  1800
slow gc-nodes-array-count/LP64                    8  1800

# The page half of the whole-heap collection (mc-mutants/gc-rebuild.sh), CPU
# time (ESBMC 8.6, Bitwuzla, 2026-12-09): one page 128 s at ILP32, 144 s in
# the devices' ABI, 219 s in the ESP32 configuration, about 500 s at LP64
# (peak 4.5 GB virtual); two pages 366 s at ILP32 (3.5 GB), about 300 to
# 350 s in the device configurations, 2677 s at LP64 (peak 6.9 GB virtual):
# the LP64 jobs, the one-page ESP32 job and the two-page family with their
# mutants are in the slow tier.
slow gc-rebuild/LP64                               8  3600
slow gc-rebuild-window/LP64                        6  3600
slow gc-rebuild/ILP32-esp32                       6  1800
slow gc-rebuild-two/LP64                          11 10800
slow gc-rebuild-two-window/LP64                    9 10800
slow gc-rebuild-two/ILP32                          8  3600
slow gc-rebuild-two-window/ILP32                   5  3600
for gc_rebuild_abi in ILP32-esp32 ILP32-abi; do
  slow "gc-rebuild-two/$gc_rebuild_abi" 8 7200
done
slow gc-rebuild-two-window/ILP32-esp32              5  7200
slow gc-rebuild-two-order/ILP32                     5  3600
slow gc-rebuild-two-spare/ILP32                     5  3600
# The sweep mode's families (hosts only, CMake TOIT_SANDBOX_RUST_GC_SWEEP;
# mc-mutants/gc-rebuild.sh): one page at ILP32 in the fast tier, the rest
# here (budgets as the compacting families' of the same size, not yet
# measured: the first slow run sets them).
# sweep/LP64: peak 7.30 GB virtual of 8 (e5-review, gen-package's slow
# run, 1076-1229 s): 10 GB for margin. sweep-two/LP64: out of memory at
# 11 GB twice since the harness grew (e5-review, gen-package 48f0565ef: peak
# 9.63 GB resident, 10.75 virtual, after 200-520 s; it passed at 8.56 GB
# before): 16 GB (about 1.5 times the last peak, below sweep-three's 17.1
# virtual), the timeout doubled as no verdict measured its time since.
slow gc-rebuild-sweep/LP64                        10  3600
slow gc-rebuild-sweep-two/LP64                     16 21600
slow gc-rebuild-sweep-two/ILP32                    8  3600
slow gc-rebuild-sweep-two-spare/ILP32              7  3600
# sweep-three/LP64: out of memory at 12 GB after 80 s (gc/sweep-s1
# 668b0345d, log mc-r3); 24 GB tried (review of EVACUATE.md 9.8).
slow gc-rebuild-sweep-three/LP64                   24 43200
slow gc-rebuild-sweep-three/ILP32                  10 10800
# The evacuation mode's families (hosts only, CMake TOIT_SANDBOX_RUST_GC_EVACUATE;
# mc-mutants/gc-rebuild.sh): all here. The smallest configuration (one page,
# no free slot) measured 520-600 s CPU, 2.8 GB (2026-12-10, load 20-66;
# with the compacting and sweeping paths cut after the policy, CXXV_EVAC_ONLY),
# its mutants 260-330 s CPU, above 4 GB: beyond the tier rule's 150 s (no
# smaller configuration found: 4 KB pages 502 s, without pointer and bounds
# checks 429 s, with tables that never grow 501 s, one partition of the page
# top 396 s; Boolector and Z3 slower). The others, measured at e4f478b98
# (2026-12-10/11, load up to 74; caps about 1.5 times the peak resident,
# timeouts 4 times the CPU time, as the tier rule says): -target/ILP32
# 1709 s, 4.9 GB; -target/LP64 8294 s, 10.3 GB; -two/ILP32 2034 s, 7.0 GB;
# -two/LP64 26904 s, 15.9 GB (18.5 virtual).
slow gc-rebuild-evac/ILP32                         6  2400
for gc_rebuild_mutant in roots nodes pages admit waste moved policy nopage nopage-forced; do
  slow "gc-rebuild-evac-$gc_rebuild_mutant/ILP32" 5 1800
done
# evac/LP64: peak 8.10 GB virtual of 10 (e5-review; 8.09 in gen-package's
# slow run) before the harness modelled trusted heaps with a floor
# (consolidated-fixes): 12 GB for margin.
slow gc-rebuild-evac/LP64                          12 7500
slow gc-rebuild-evac-target/ILP32                  10 10800
slow gc-rebuild-evac-target/LP64                   18 36000
slow gc-rebuild-evac-two/ILP32                     12 10800
slow gc-rebuild-evac-two/LP64                      26 108000
# The target pages' mutants (review of 9.8): on the -target configuration
# (a target page added), budgets as its job's, doubled for run.sh's recheck
# when the stub's own check is the first violation; the -slots job (one
# page, two free slots: `want` exceeded) and its mutant as -two/ILP32's
# (the same table size).
for gc_rebuild_mutant in sentinel margin trusted-margin; do
  slow "gc-rebuild-evac-$gc_rebuild_mutant/ILP32" 8 21600
done
slow gc-rebuild-evac-external/ILP32                12 21600
slow gc-rebuild-evac-slots/ILP32                   12 10800
slow gc-rebuild-evac-slots-want/ILP32              12 10800
# The combined modes' handover with the VM's collection (mc-mutants/
# gen-sweep.sh, harness gc_rebuild_gen.cc: gc_rebuild.cc with generations
# compiled in), measured on integrate/round-4a (2026-12-23, load 10-40):
# gc-rebuild-gen-empty ILP32 116 s, 3.4 GB virtual, LP64 156 s, 7.5 GB;
# -sweep ILP32 439 s, 3.9 GB, LP64 1797 s, 8.8 GB; -sweep-two/ILP32 1728 s,
# 6.5 GB; -evac/ILP32 517 s, 4.5 GB; -evac-target/ILP32 2190 s, 6.9 GB. (Before the extraction took the
# statistics counter out of the heap object, gen-sweep.sh, they ran out of
# memory at 16 and 24 GB.) The mutants as their families.
for gen_sweep_job in gc-rebuild-gen-empty gc-rebuild-gen-empty-first; do
  slow "$gen_sweep_job/LP64" 12 7200
  slow "$gen_sweep_job/ILP32" 6 7200
done
for gen_sweep_job in gc-rebuild-gen-sweep gc-rebuild-gen-sweep-skip-pays gc-rebuild-gen-sweep-owed \
                     gc-rebuild-gen-sweep-kept-tn gc-rebuild-gen-sweep-open; do
  slow "$gen_sweep_job/LP64" 12 7200
  slow "$gen_sweep_job/ILP32" 6 7200
done
for gen_sweep_job in gc-rebuild-gen-sweep-two gc-rebuild-gen-sweep-two-unmoved gc-rebuild-gen-sweep-two-tail; do
  slow "$gen_sweep_job/ILP32" 8 7200
done
for gen_sweep_job in gc-rebuild-gen-evac gc-rebuild-gen-evac-owed; do
  slow "$gen_sweep_job/ILP32" 6 7200
done
for gen_sweep_job in gc-rebuild-gen-evac-target gc-rebuild-gen-evac-target-young; do
  slow "$gen_sweep_job/ILP32" 9 10800
done
