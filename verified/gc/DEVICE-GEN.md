# The proved generational modes on a device (measurement)

## Status since 2026-12-26 (read first)

Every measurement here is of the experimental device build before the
commit of 2026-12-26 (ce4e03ced), which removed the evacuating combined
mode, aging, split promotion, the tails, the bound rule and their Kconfig
options. In the experimental device build of 4ba75b7be, src/sandbox_gc.cc
reads no environment on an embedded target, so the build selects the C++
generational collector for every heap; none of these configurations can be
built from that code. The measurements are kept as data for the proof plan
(docs/sandbox-guarantee.md section 2.8, U10); nothing in this document is
in force, with one exception: the collections handed to a scheduler thread
(sections 52, 58 and 59) are common code that every build runs, and the
in-force row "The collections handed to a scheduler thread" and item U10
of docs/sandbox-guarantee.md section 2.8 cite section 58 (device soaks
of the hand-off, as of e6bb5f500), section 59 (the trust status of the
hand-off and its plan (2), lock reachability) and section 67 (the plan of
a model-checker job of the retry loop, for G1, "every refusal follows a
try-hard compaction"). They are cited as evidence and plans for code that
still runs (the hand-off was fixed after section 58; its current statement
is that row); the
backing that section 67 lists for G1 ("(P1) model-checked") is gone
with the sweep policy's model-checker jobs (`gc-rebuild-sweep*`,
`gc-sweep-tails`), removed on 2026-12-26.

## Historical: describes the collector before 2026-12-26; not in force

Branch `gc/gen-device` (from `gc/aging-proofs` a789d2578; a SIDE branch,
everything trusted here was PROPOSED, in force since 2026-12-19 for hosts;
the experimental device build stays outside the texts' scope; nothing
reaches the main line).
Durable copy, scripts, programs and logs:
`opentoit-sandbox-artifacts/gc-gen-device/`. No proof, theorem, assumption
text or model-checker harness changed.

## Where the proved collector stands on devices today (2026-12-19, stage 12)

(Stage 14, 2026-12-20, sections 75-78: the experimental build's default
adds split promotion at 25 %: the workloads' peaks 584 instead of 624 KB
against the default firmware's 428, GC cycles 1.05x the default's, wall
time +1.0 % against A1h512 of the same code layout, dl90 still
completes; the table below is stage 12's.)

Branch `gc/device-combined` (stages 10 and 11 merged, the review's code
fixes); configuration **A1h512**: the evacuating combined mode, aging
25 %, mark-scan + fused-slide + page-bounds + the 512-entry mark stack,
every collection on a scheduler thread (the hand-off), the bound rule 1
with the old pages' tails counted for the system process only, the
stage-5 cuts; it is now the experimental build's Kconfig default. Against
the default firmware (C++ collector), the six trusted gendrv workloads,
program images at the fixed 5 KB placement (section 70):

| | classic ESP32 (e1 / e2, 3 runs each) | ESP32-C6 (2 runs) |
|---|---|---|
| GC cycles | **0.99-1.01x** (1,540-1,568 / 1,554-1,556 Mcyc) | **0.73x** |
| wall time | **+0.0 %** (46.51 / 46.48 s; -1.4 to +0.5 % over three code layouts) | +0.2 % |
| longest collection | 25.1-25.4 / 16.2-16.5 ms (1.5x) | 18.0 / 13.8 ms (1.3x) |
| free at start / least free at a collection | 103.5 / 107.9 KB; 1.6-2.5 / 5.9 KB | 131.0 / 130.2 KB; 16.6 / 13.7 KB |
| sum of the workloads' peaks | 616-632 / 428 KB | 652 / 428 KB |
| dl90 (a 90 KB live set) | completes 6/6 (default 0/6) | 2/2 (default 0/2) |
| firmware (toit.bin) | +32.0 KB, no IRAM | +31.3 KB |
| 15-minute soak | 14 rounds, no restart or crash; dl60 out of memory 2x, alloc20x3 1x (default: 15 rounds, dl60 4x) | not run |

The proved collector is now at the default's GC cycles and wall time on
the classic ESP32 and below them on the C6; what remains is the pause
(1.5x: compactions of a full 90 KB heap), memory (the peaks, 4.3 KB less
at start), the multi-process workload service20x2 (+2.2 s of wall time,
half of it outside the collector: page refills in its message primitives
and cross-process waits), and the placement of unpinned flash code, which
moves single workloads by up to 1 s in EITHER firmware whenever code
changes size (stage 11's "+9.2 %" was such a placement; section 71).
Proved: the collector's entries, the 512-entry mark stack; unproved with
written plans: the hand-off protocol (section 59), the bound rule and the
tails setting (policy, model-checked properties; section 67); the
device configuration is still behind the experiment option (section 74).

*Product risk of the bound rule* (review of the bound rule, A7): under it
a trusted heap below the growth mark keeps its sweeps' fillers and tails
until a collection for another process reaches it. Allocations outside the
VM (WiFi, lwIP; TLS and BLE ask for a cross-process collection) get no
collection. Measured on the classic ESP32 without WiFi or BLE: the least
free memory at a collection 2.4-2.5 KB in stage 11 (rule 0: 1.6-2.2; the
C++ collector 3.5-4.1; stage 12's runs: 1.6-2.5 against 5.9); the
workloads' peaks 40-75 KB above rule 0. Driver allocation failures were
not measured; a product configuration needs a run with WiFi, TLS and a
sandbox under memory pressure at once. Newly possible: a sandbox refused
because a trusted heap that was not paused in time kept space a
compaction would have freed.

## The stages in short (older first; the numbers are each stage's)

**Stage 2** (sections 12-18, branch `gc/gen-device-pause`): per-phase
cycles on the device. The longest collection is always a compaction at
the heap's limit; half of a full collection is the trace, and a proved
compaction costs 2.0-2.2x a C++ mark-compact at the same used size (1.25-1.5x with all seven features). A
one-page minor collection is 1.9-2.1x a one-page scavenge (not 5x: the
old "310 kcyc" counted the full collections); its glue is 25-35 kcyc and
glue cuts gain nothing. The proved speed features, enabled in the
experimental build only (Kconfig `TOIT_SANDBOX_RUST_GC_EXPERIMENT_FEATURES`),
do: `page-bounds` -15 %, `large-mark-stack` another -21 to -36 % of full
collections (rescans), `mark-scan` -13 to -28 % of a minor collection;
`page-guess`/`page-shift`/`page-bracket` alone are slower on the device.
Best measured: `me-y0a25` + all seven features: 0.65x the C++
collector's GC cycles, longest collection 28.9 ms against 20.7 (1.40x;
stage 1: 2.26x), gcload heaps 1.01-1.10x; it needs 4 KB more stack per
scheduler thread. Without that: mark-scan + fused-slide + page-bounds
(verified as a subset): 0.88x, 35.1 ms. A minor collection at a 16 KB
quota is allowed by the texts only where E6 holds; a prototype gained
nothing. Next proof item: a 256-entry mark stack (half a day).

**Stage 3** (section 19, branch `gc/mark-stack-256`): counted, 256
entries do not help (every dl full collection still overflows: Toit's
500-element arraylets push up to 511 entries); a 512-entry stack is
proved (crate feature `mark-stack-512`, verified in `check.sh` as the
experimental device configuration) and gives B's collector (C: 0.69x the
C++ GC cycles, longest 28.9 ms) with 2.7 KB of the C6's scheduler stack
left (B: 0.7 KB, A: 4.2 KB). Before it ships: collections also run on
the NimBLE host task (4 KB) and under mbedTLS's allocation hook, unmeasured.

**Stage 4** (sections 20-25, branch `gc/esp32-classic`): the same
measurements on a **classic ESP32** with its real memory (no ballast).
Compacting alone: 3.6-11.4x the C++ GC cycles (4.49x): as on the C6. The
evacuating combined mode is NOT at parity there: me-y0a25 1.84x, A 1.77x,
C 1.56x (C6: 1.07 / 0.84-0.88 / 0.69x): the proved configurations leave
71-75 KB free at the driver's start (C++: 106.5 KB), the heaps run at their
limit and minor collections fall back to full compactions when no
to-space page is free; the C6's ballast hid both. With the same start
memory the C++ collector fails 30-60 KB live sets that the proved modes
complete. Longest collection C 1.57x, A 1.85x the C++'s; perfbench GC
cycles 0.62-0.77x; in 15-minute soaks A and C each had one
system-process out-of-memory restart (C++: none); C overflows the NimBLE
task's stack on a BLE scan callback that collects (STACK-DEPTH.md
section 7). One table per conclusion: section 24.

**Stage 5** (sections 26-30, branch `gc/esp32-memory`): where the classic
ESP32's memory went. The 35.9 KB that A left at the driver's start were
garbage the trusted room let idle heaps keep (24.6 KB of the system
process's dead external byte arrays, the gcload image's chunks; 12 KB of
young pages and old tails in the system process and the driver), 2.4 KB
of collector tables and 0.4 KB of static memory, less the C++ collector's
4 KB spare chunk; after a round the minor tables add 4-5 KB per heap (1 KB
of them unused with aging). Experimental cuts (a young space that scales
with the old space and counts external memory, a minor collection before
a message's blocks are adopted when it is full, no room for the system
process, the minor tables given back, the young space on top of a trusted
container's limit) bring the start to 99.4-103.4 KB (C++: 106.5) and A to
1.38x the C++ collector's GC cycles (stage 4: 1.77x; dl30/dl60 at parity,
dl90 completes). The system process's out-of-memory restart was a glue
defect: a heap with generations failed an allocation when the system heap
refused its fresh page although its last old page had room; fixed by
reopening that tail (T2 with E6, as at the limit); four 15-minute soaks
with the fix and the cuts had no restart (before: one in each of 3). The remaining gap is
the cost of one proved collection on this chip (three times a scavenge;
twice on the C6), in the multi-process workloads.

**Stage 6** (sections 31-36, branch `gc/esp32-cost`): what one proved
collection costs on the classic ESP32, with the Xtensa performance monitor
per phase (instructions, code and data stalls, window exceptions). The
"three times a scavenge" is per collection of a 2-4-page young space
against a one-page scavenge, and it is the same 2-3x on the C6 in the same
configuration; per young page the proved minor collection is 0.7-1.3x a
scavenge. Neither collector runs from IRAM (map: the C++ scavenger is in
the pinned hot flash group, the proved collector and its glue in 22 KB of
unpinned flash); on the classic ESP32 29-77 % of every minor collection's and scavenge's cycles
are code-fetch stalls (DIO flash at 40 MHz), worse with both cores busy.
The minor path in IRAM (13.8 KB, linker-side placement, experiment only)
takes 43-55 % off a minor collection and makes the GC cycles
layout-independent: A reaches 1.12x the C++ collector's GC cycles (1.17x
the default firmware's), wall time 8 % below *(below `gen`; corrected
2026-12-16, stage 7: `gen` and every experimental build ran at a slow
placement of the program images; at the default firmware's placement the
comparison is section 38's)*, but the IRAM comes out of the
heap on this chip (12.6 KB: start memory 86-90 KB against 106.5), which
misses the memory target; without it the best is 1.22-1.27x. Pinning in
flash and opt-level 3 do not help; window exceptions, data stalls and the
missing NSAU are small. What remains: IRAM that is not heap (the Bluetooth
controller's, the core's), the full collections at the limit in
service20x2 (policy), and full collections at twice the C++'s
instructions (proof work).

**Stage 7** (sections 37-42, branch `gc/esp32-wall`): the wall time against
the DEFAULT firmware, and the compactions at the limit. Stage 6's open
"+7 s outside the collector" of the C++ collector inside the experimental
build is **flash layout, not code**: the mutator executes the default's
instructions (+0.8 %) and stalls more on the flash cache, because the
experimental build's 3.3 KB of extra rodata moves the program images to
another offset modulo the cache's 16 KB way; moved back, it runs in 44.3 s
against the default's 43.9 s. The same firmware varies by up to 12 %
(43.8-49.2 s) with that offset, and the default firmware sits at the best
offset measured, so every earlier classic-ESP32 wall time compared
layouts as much as collectors. At the default firmware's placement:
proved compacting +45 %, A +11 %, A with the minor path in IRAM +4 %
(stage 6 said "at parity" and "8 % below", against `gen`); over three
placements +42 %, +8 %, +2 %. The full collections at the heaps' limits
(finding 2) come from young pages the system heap refused (28-80 % by
workload) and the heaps' limits (35-84 %); 77-96 % of them compact by the
reviewed rule "a bound compacts" (the classic ESP32 runs below the growth
mark); no policy change inside the reviewed rules took more than 3 % off
(a minor collection after a refused page or at the limit, the spare page,
the tables kept, no or less room, aging 50 % all measured); relaxing the
bound rule for trusted heaps would at most bring A's GC cycles from 1.31x
to about 1.04x the default's (estimate, not implemented).

**Stage 10** (sections 52-60, branch `gc/off-thread`; stage 9, sections
45-51, is on `gc/consolidated-device`): collections that threads other
than the scheduler threads request (NimBLE callbacks, the mbedTLS hook on
the TLS thread and under LE-SC pairing, the C API from foreign tasks) are
**handed to a scheduler thread** (common code, every collector): the
requester waits, bounded (taken within 1 s, done within 3 s, else its
allocation fails). The 4 KB NimBLE task keeps 2.8 KB (ESP32) / 3.1 KB (C6)
whatever the collector (before: C++ 1.8 / 2.5 KB, A 1.2 / 1.9 KB, C
overflow); a foreign task needs 0.6 instead of up to 4.3 KB. Trusted texts
unchanged; one harness fixture adapted. With collections only on the
8 KB scheduler threads the **512-entry mark stack** fits (1.9-2.2 KB left
on the ESP32, 2.7 KB on the C6; rule: static margin >= 1 KB and measured
>= 1.5 KB) and stays in the frame. Classic ESP32 (fixed image placement),
**A512** (A + `mark-stack-512`, verified as its own configuration):
1.09-1.10x the default firmware's GC cycles (stage 9's A: 1.16x), wall
+10.4 % (+12.5 %), longest collection 25.3 ms = 1.52x (1.9x); the three
page features add nothing (C: 1.14-1.15x). C6: A512 0.83x, +3.1 %. Soaks:
gendrv 15 min clean (as stage 9); with BLE and forced collections a first
version starved the BLE scan's process into the scheduler's 10 s
dead-lock FATAL (a callback waited for two collections while holding the
BLE lock), fixed (e6bb5f500; on `gc/off-thread-measure` 9ed46a863); the BLE soak then restarts the system
process out of memory like the in-place and the default collector's runs
(the regime's). Upstream: `upstream/gc-on-scheduler-thread` (BLE and TLS
paths), not pushed.

**Stage 11** (sections 61-68, branch `gc/bound-rule`, there sections
52-59; merged after stage 10 on `gc/device-combined`): the rule "a collection at a bound compacts" relaxed for
TRUSTED heaps in common code: the bound rule (`TOIT_SANDBOX_GC_BOUND_RULE`,
default 1) makes the system below the growth mark no bound for a trusted
heap's collection that neither tries hard nor is made for another process;
try-hard, another process, the quota, the floor, a refused page or
external allocation still compact, and sandboxed heaps are unchanged. Five
policy properties with the rule symbolic, model-checked (fast tier),
mutants killed. Alone it gains 2-4 % on the classic ESP32: the waste rule,
which counts the old pages' tails, compacts instead (stage 7's 1.04x
assumed sweeps); rule 2 (a refused page too) gains nothing and escalates
to try-hard. With the tails counted for the system process only
(`WASTE_TAILS=2`), **A1h: 1.00-1.02x the default's GC cycles (A: 1.17-1.19x) and
+9.2 % wall time (A: +11.7 %)** (the measurement-patched binary of
the same configuration: 1.06-1.08x, +7.9 %: layout), start memory and dl90
as A, 40-55 KB more in the workloads' peaks; C6 0.82x, +1.4 %. Sub-page promotion: a
shared promotion page fails `ev_ok`'s `mfree`; the smallest statement
change (targets with a start offset, an evacuating minor driver) is 4-6
agent-weeks; no prototype.

**Stage 12** (sections 69-74, branch `gc/device-combined`): stages 10 and
11 merged, the bound rule review's code fixes (the system process keeps
every bound unless its tails count; the experimental build's defaults are
the measured configuration; precise mutants; the risk statement), and
**A1h512** (stage 10's A512 with stage 11's rule 1 and tails setting) on
the boards: classic ESP32 0.99-1.01x the default firmware's GC cycles,
wall time +0.0 % (-1.4 to +0.5 % over three code layouts), longest
collection 25.1-25.4 ms (1.5x), dl90 completes; C6 0.73x, +0.2 %. The
rule, not the tails setting, is the gain (rule 0 with the same tails:
1.15x, +2.7 %). Stage 11's "+9.2 % wall at parity" was placement: alloc30
and alloc20x3 move by up to 1 s in either firmware with any code-size
change; the systematic part is service20x2 (+2.2 s, half outside the
collector: page refills in its message primitives, cross-process waits),
balanced by dl30 and dl60 (-1.8 s). Pinning the collector with its
allocation path: -2 to -5 % GC cycles, +1.1 % wall over three code
layouts (its fixed addresses share the hot group's cache sets).

**Stage 14** (sections 75-78, branch `gc/split-promotion`; DENSE.md
section 10): split promotion (`TOIT_SANDBOX_GC_SPLIT=X`: the last kept
page of a minor collection stays young when filled below X %) on the
classic ESP32 e1, 4 runs each: X = 25 cuts dl30/dl60's old-space growth
per promoted byte from 1.67-1.74 to 1.16-1.17 and the sum of the
workloads' peaks by 40 KB (of +196 KB against the default firmware), for
+4 % GC cycles (1.05x the default) and +1.0 % wall time; X = 50 loses dl90,
X = 100 doubles the GC cycles (capped at 50 now). The split's cost is more
minor collections (+19-28 %), not dearer ones. The rest of the memory gap
is the young space and the tails, not promotion. X = 25 is the
experimental build's default now.

Short version (section 9): the classic-ESP32 rig boards were absent, so
the device runs are on the ESP32-C6 with a classic ESP32's free memory.
The proved compacting collector alone costs 3.1-11x the C++ collector's
GC cycles (proxy: holds). Of the combined modes only the evacuating one
reaches the C++ collector (0.99-1.07x summed; aging 25: 1.03x), the sweep
mode 1.45-1.66x; per workload 0.55-1.84x, not the proxy's 0.19-1.0x.
New on the device: the longest collection is 1.3-3.7x the C++'s (up to
47 ms on 90 KB live). Memory: peak heap 1.0-2.1x, but no less free
system memory, a larger live set fits, and dl60 never ran out of memory in
the soak (the C++ collector: 8 of 17 rounds). Firmware +15.7 KB over the
compacting build, tables 4-6 KB per heap. Device default if the owner
approves the texts: `rust-minor-evacuate-all`, aging 25 %, tails as waste,
the policy's young space, slot room 256 words. No classic-ESP32 run yet
(section 10).

## 1. What a device build needed [done]

All of it is EXPERIMENTAL and default off; with both new Kconfig options
off the classic-ESP32 firmware's 16 other loaded sections are byte-identical
to the base's (`scripts/cmp-loaded.sh f2base f2`: only `.flash.appdesc`
differs, in the git-describe string).

| change | where | what |
|---|---|---|
| Kconfig `TOIT_SANDBOX_RUST_GC_EXPERIMENT` (bool, depends on `TOIT_SANDBOX_RUST_GC`) | `toolchains/idf/components/toit/Kconfig`, `CMakeLists.txt` | sets CMake `TOIT_SANDBOX_RUST_GC_EXPERIMENT` |
| CMake: embedded builds with the option enable GEN, SWEEP, EVACUATE | `verified/CMakeLists.txt` | the "refused for embedded builds" lifted only under the option; the device staticlib gets `sandbox-gc-gen`, `-sweep`, `-evacuate` (crate features `minor`, `sweep`, `evacuate`) on top of `sandbox-gc`; NONE of the host speed features |
| define `TOIT_SANDBOX_RUST_GC_EXPERIMENT` | `src/CMakeLists.txt` | PUBLIC, as the other collector options |
| mode and knobs at build time | `src/sandbox_gc.cc` (top, `sandbox_gc_mode`) | Kconfig string `TOIT_SANDBOX_RUST_GC_EXPERIMENT_ENV` ("NAME=VALUE ..."; the hosts' variable names, e.g. `TOIT_SANDBOX_GC=rust-minor-sweep-all TOIT_SANDBOX_GC_AGE_PCT=50`); under `TOIT_FREERTOS && TOIT_SANDBOX_RUST_GC_EXPERIMENT` every `getenv` of the file reads it (a `#define`), and `sandbox_gc_mode` takes the hosts' path; no environment variables |
| Kconfig `TOIT_GC_DEVICE_STATS` (bool) | Kconfig, component CMake (PUBLIC define), `src/heap.h/.cc`, `two_space_heap.h`, `sandbox_gc.cc` (`device_gc_kind_`, three `#ifdef` lines) | every collection timed in CPU cycles (`esp_cpu_get_cycle_count`, per core; a collection that moved cores is timed by the us clock) around `TwoSpaceHeap::collect` in `ObjectHeap::gc`, by kind; one `GCDEV` line per heap when it dies: collections and kilocycles per kind, the longest, the largest heap size seen around a collection, the least free memory and least largest free block at a collection's start, the collector's table bytes |
| portability fix | `src/sandbox_gc.cc` (`rust_sweep_record`, `rust_gen_print_stats`) | three printf calls passed `uint32` to `%u` (`uint32` is `long` on Xtensa: `-Werror=format`); cast to `unsigned`. No other host glue change was needed: allocation is `malloc`/`calloc` as on hosts, pages are 4 kB-aligned chunks, the card table is GcMetadata's (there on every build), nothing overflowed at 32 bits in these runs |

Write barrier: nothing to switch on. The verified core's barrier
(`view::write_barrier` / `store_marked`) and the C++ barrier
(`GcMetadata::insert_into_remembered_set`) run in every device build
today, for the C++ collector's scavenges; GENERATIONAL.md section 14
proved the contract of the code that already runs (device code identical).
The proved minor collection reads the same card bytes.

Changes in `src/sandbox_gc.cc`, for merging with `gc/aging-glue`: the
`getenv` shim block after `#ifdef TOIT_SANDBOX_COPYING_HEAP`, the changed
`#if` at the top of `sandbox_gc_mode`, two `#ifdef TOIT_GC_DEVICE_STATS`
blocks in `TwoSpaceHeap::collect`, the three casts. `rust_gen_age_cards`
is untouched.

## 2. Method [measured]

**Board.** The classic-ESP32 rig boards (`/dev/ttyEsp32Board1/2`) were NOT
connected during this work (no `/dev/ttyEsp32*` node at any check; the udev
rule's serials are absent from `/dev/serial/by-id`; the S3 rig boards
neither). As the brief allows when the classic boards are unusable, every
device number below is from the ESP32-C6 (by-id
`usb-1a86_USB_Single_Serial_5959032636-if00`; RISC-V, 160 MHz, single core,
no SPIRAM, 4 kB pages), every flash after `scripts/guard.sh` (path
allow-list + esptool chip check), full erase, no WiFi. To give the
workloads a classic ESP32's room, the driver takes memory (4 KB byte arrays
it holds) until the system has 128 KB free (the classic ESP32's free memory
at the first container line, gc-all-device section 1): every configuration
starts its workloads at 127-131 KB free, largest block 98-102 KB. The C6
is a proxy for the classic ESP32: same page size, word size and free
memory; another ISA, clock, cache and allocator layout. Its timings were
stable to within 0-2 % between runs (no bimodal flash-cache effect seen).
The classic ESP32 firmware was built (sizes, identity) but not run.

**Builds.** One experimental firmware per configuration (`fw-gen.sh x-<V>`:
format 2 on the core, sandboxes, `TOIT_SANDBOX_RUST_GC` + `_ALL` with the
Kconfig policy defaults of gc-all-device, `TOIT_GC_DEVICE_STATS`,
`TOIT_SANDBOX_RUST_GC_EXPERIMENT` and the mode string); all share one build
directory and differ in the Kconfig string only. `gen` is the same
firmware with `TOIT_SANDBOX_GC=generational` (the C++ collector; VM spare
chunk on). Common knobs: `TOIT_GC_STATS=1` (GCGEN2 lines),
`TOIT_SANDBOX_GC_GEN_ROOM=256` (section 5).

| name | collector (hosts' `TOIT_SANDBOX_GC`) | knobs |
|---|---|---|
| gen | the C++ generational collector | |
| comp | `rust-inplace-all` (proved compacting alone; what devices can enable today) | |
| minor | `rust-inplace-minor-all` | `GEN_MIN_KB=0` (the proxy's `minor:g0`) |
| minora | minor + aging | `GEN_MIN_KB=0 AGE_PCT=50 WASTE_TAILS=1` |
| ms | `rust-minor-sweep-all` | GENSWEEP.md 8 defaults |
| msa | ms + aging + tails as waste | `AGE_PCT=50 WASTE_TAILS=1` |
| me | `rust-minor-evacuate-all` | GENSWEEP.md 8 defaults |
| mea | me + aging + tails as waste | `AGE_PCT=50 WASTE_TAILS=1` |

**Workloads** (`progs/gendrv/gendrv.toit`, the boot container; each
workload a trusted child container, i.e. a heap of its own whose GCDEV line
is printed when it dies; the list once per boot; 3 boots per firmware:
the first after flashing, two after resets): the proxy study's programs
scaled to the room: device-load at 30, 60 and 90 KB live (`dl30`, `dl60`,
`dl90`; 6/6/4 rounds; 100 KB live was not tried: at 90 KB the C++
collector already runs out of memory), small-load `alloc 30 KB x 4 rounds`,
`steady 40 KB x 40`, `alloc 20 KB x 2 rounds in 3 processes`,
`service 20 KB, 10 rounds, 2 clients`, and gcload `strings` and `worker`
in an UNTRUSTED container (16 KB heap quota; the worker with RPC to a
provider: the sandbox gcload soak's loop), installed at run time from an
asset with its certificate. GC Mcyc = million CPU cycles inside
`TwoSpaceHeap::collect`, summed over the workload's heaps; longest in ms at
160 MHz; peak = the largest heap size (sum over the workload's heaps) seen
at a collection; min free = the least free system memory at the start of
a collection. Medians of 3 runs (`scripts/table.sh`; full table with the
kinds, the least largest block and the table bytes:
`logs/table-c6main.md`; GCGEN2 sums: `logs/gen2-c6main.txt`).

## 3. Results: the eight configurations on the device (C6, 3 runs each) [measured]

All 24 boots ran the list to the end: no panic, reset, `Guru Meditation`,
FATAL or verifier failure (`logs/c6-x-*-gendrv-r[123].txt`, the
`faults` column of `logs/chain-c6main.txt`). `*`: the workload ran out of
memory in all 3 runs (exit 1; only `dl90`: the C++ collector, minor,
minora, ms).

Total GC time (Mcyc, median of 3; in parentheses: against the C++
collector). Run-to-run spread of the GC cycles: under 3 % for every
single-process workload, up to 10 % for the multi-process ones.

| workload | gen | comp | minor | minora | ms | msa | me | mea |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| dl30 | 239 (1.00) | 741 (3.10) | 252 (1.05) | 322 (1.35) | 178 (0.74) | 268 (1.12) | 132 (0.55) | 169 (0.71) |
| dl60 | 312 (1.00) | 963 (3.09) | 294 (0.94) | 419 (1.35) | 290 (0.93) | 330 (1.06) | 175 (0.56) | 396 (1.27) |
| dl90 | 61* | 834 | 159* | 117* | 66* | 324 | 227 | 308 |
| alloc30 | 98 (1.00) | 389 (3.95) | 199 (2.02) | 115 (1.17) | 168 (1.71) | 99 (1.01) | 121 (1.23) | 62 (0.63) |
| steady40 | 17 (1.00) | 186 (10.94) | 61 (3.59) | 21 (1.21) | 56 (3.30) | 28 (1.64) | 29 (1.69) | 13 (0.79) |
| alloc20x3 | 150 (1.00) | 1182 (7.86) | 626 (4.16) | 484 (3.21) | 493 (3.28) | 361 (2.40) | 277 (1.84) | 247 (1.64) |
| service20x2 | 91 (1.00) | 328 (3.61) | 306 (3.37) | 316 (3.48) | 324 (3.57) | 229 (2.53) | 160 (1.77) | 81 (0.89) |
| gc-strings | 23 (1.00) | 38 (1.66) | 40 (1.72) | 40 (1.72) | 40 (1.74) | 40 (1.74) | 40 (1.74) | 40 (1.74) |
| gc-worker | 301 (1.00) | 424 (1.41) | 431 (1.43) | 431 (1.43) | 433 (1.44) | 433 (1.44) | 433 (1.44) | 433 (1.44) |

Sum over the six trusted workloads that every collector runs (dl30, dl60,
alloc30, steady40, alloc20x3, service20x2): gen 907 Mcyc; comp 3,789
(4.2x); minor 1,438 (1.6x); minora 1,677 (1.8x); ms 1,509 (1.7x); msa
1,316 (1.5x); **me 895 (0.99x); mea 968 (1.07x)**.

Longest collection (ms at 160 MHz, max over the 3 runs) / peak heap KB
(the workload's heaps, max) / least free system memory at a collection
(KB, min) / wall time (s, median; the min-max over the 3 runs is in
`logs/table-c6main.md`, under 2 % apart except msa alloc20x3 15.0-17.6,
mea alloc20x3 12.7-14.7, mea dl60 8.5-9.3):

longest ms / peak KB / min free KB / wall s
| workload | gen | comp | minor | minora | ms | msa | me | mea |
|---|---|---|---|---|---|---|---|---|
| dl30 | 9.4 / 96 / 25 / 8.00 | 20.9 / 80 / 26 / 11.11 | 21.4 / 112 / 19 / 8.11 | 20.4 / 92 / 9 / 8.61 | 20.4 / 116 / 12 / 7.63 | 20.8 / 100 / 12 / 8.21 | 19.2 / 112 / 23 / 7.46 | 19.9 / 120 / 30 / 7.76 |
| dl60 | 14.9 / 92 / 17 / 8.53 | 32.4 / 104 / 33 / 12.72 | 34.0 / 116 / 14 / 8.42 | 33.6 / 100 / 16 / 9.27 | 34.1 / 112 / 18 / 8.38 | 35.0 / 120 / 16 / 8.69 | 35.0 / 140 / 26 / 7.76 | 33.4 / 132 / 32 / 9.24 |
| dl90 | 20.8 / 108 / 17 / 1.02* | 45.8 / 116 / 33 / 9.78 | 45.6 / 108 / 20 / 1.65* | 46.3 / 112 / 11 / 1.38* | 44.7 / 104 / 18 / 1.04* | 46.9 / 128 / 18 / 6.57 | 47.1 / 140 / 26 / 5.99 | 46.4 / 136 / 31 / 6.51 |
| alloc30 | 2.7 / 28 / 81 / 8.83 | 9.9 / 44 / 78 / 10.46 | 10.0 / 48 / 63 / 9.17 | 9.7 / 44 / 56 / 8.90 | 10.8 / 64 / 35 / 8.97 | 10.2 / 52 / 64 / 8.86 | 9.6 / 64 / 56 / 8.79 | 5.6 / 56 / 69 / 8.44 |
| steady40 | 2.3 / 48 / 61 / 3.41 | 7.5 / 52 / 57 / 4.62 | 8.3 / 80 / 18 / 3.79 | 5.0 / 52 / 28 / 3.51 | 8.5 / 80 / 14 / 3.77 | 6.5 / 56 / 40 / 3.59 | 8.3 / 88 / 31 / 3.62 | 5.5 / 64 / 57 / 3.50 |
| alloc20x3 | 3.0 / 76 / 28 / 13.43 | 7.0 / 108 / 34 / 20.05 | 7.3 / 116 / 14 / 16.66 | 6.9 / 112 / 9 / 17.64 | 7.3 / 164 / 11 / 15.70 | 7.5 / 132 / 17 / 15.96 | 7.4 / 164 / 16 / 14.24 | 7.0 / 144 / 19 / 14.27 |
| service20x2 | 7.5 / 96 / 21 / 4.66 | 13.0 / 96 / 48 / 6.46 | 14.0 / 132 / 15 / 6.86 | 13.8 / 124 / 14 / 7.02 | 14.0 / 136 / 15 / 6.86 | 13.9 / 128 / 10 / 5.94 | 14.4 / 200 / 15 / 5.46 | 13.5 / 152 / 22 / 4.55 |
| gc-strings | 1.5 / 28 / 91 / 5.04 | 1.8 / 32 / 82 / 5.25 | 1.9 / 36 / 67 / 5.24 | 1.9 / 36 / 73 / 5.24 | 2.0 / 40 / 54 / 5.25 | 1.8 / 40 / 73 / 5.29 | 1.8 / 40 / 91 / 5.30 | 1.8 / 40 / 89 / 5.33 |
| gc-worker | 1.6 / 24 / 94 / 4.26 | 2.7 / 36 / 68 / 4.83 | 2.7 / 36 / 37 / 4.94 | 2.8 / 36 / 42 / 4.96 | 2.7 / 36 / 35 / 4.97 | 2.8 / 36 / 46 / 5.02 | 2.7 / 40 / 80 / 5.01 | 2.8 / 40 / 58 / 5.03 |

Reading the tables:

- **The compacting collector alone** (what devices can enable today):
  3.1-11x the C++ collector's GC cycles on the allocating trusted
  workloads (4.2x summed), wall time +18 % to +49 %, longest collection
  2-3x. The proxy said 2.9-44x: **holds**.
- **The combined modes**: the proxy said 0.19-1.0x on every workload.
  On the device that **holds only for the evacuating mode, and only in
  sum**: me 0.55-1.84x (0.99x summed), mea 0.63-1.64x (1.07x); the sweep
  mode is 0.74-3.6x (1.66x), aging + tails as waste brings it to 1.45x;
  compacting + minor 0.94-4.2x (1.9x). The single-heap device-load and the
  allocation loops are at or below the C++ collector with me/mea; the
  multi-process workloads (alloc20x3: three spawned heaps of 20 KB live;
  service20x2: a provider and two clients) stay at 1.6-1.8x with me and
  0.9-1.6x with mea.
- **Pauses: the proxy's "longest at or below the C++'s" does not hold.**
  The C++ collector's longest collection is a scavenge (2.3-3.0 ms) where
  the old space stays small and an old-space mark-compact (9-21 ms) on
  dl30-dl90; every proved mode has full collections of 5.5-10 ms on the
  small workloads and 19-47 ms on dl30-dl90 (1.3-3.7x).
- **Memory: about the proxy's picture.** Peak heap (sum over a workload's
  heaps) 1.0-2.1x the C++'s (proxy: 1.4-3.6x); the least free system
  memory at a collection is NOT worse with me/mea (15-30 KB against
  17-25 KB with the C++ collector): with every heap collected by the
  proved collector the other heaps (system process, driver) are smaller
  and there is no VM spare chunk.
- **Fit**: dl90 (90 KB live in about 128 KB free) runs out of memory with
  the C++ collector, minor, minora and ms in every run, and completes with
  comp, msa, me and mea in every run.
- **Sandboxed heaps** (gcload, 16 KB quota): no minor collection runs
  there (the quota decides every collection: full ones); every proved mode
  costs 1.4-1.7x the C++ collector's cycles (proxy: 0.55-1.03x), wall
  +4 % (strings) and +17 % (worker).
- End-to-end, me/mea are within -9 % to +8 % of the C++ collector on the
  trusted workloads (dl60 me 7.76 s against 8.53 s, mea alloc30 8.44
  against 8.83, mea dl60 9.24 against 8.53); comp is +18 % to +49 %.

Why the device differs from the proxy [measured, `logs/gen2-c6main.txt`]:
most full collections of the minor modes are at the heap's limit
(`full_why` limit: 171 of 210 in ms dl30, 316 of 319 in ms alloc30):
whole-page promotion doubles a small old space fast; aging removes them
where the survivors fit half a page (alloc30, steady40: 1,320 of 1,389
minors aged in msa, full collections 319 -> 21). And the device's young
space is not the proxy's: on the device the trusted heaps' growth policy
of the ALL configuration (Kconfig `TOIT_SANDBOX_RUST_GC_TRUSTED_*`:
growth target 25 % of the kept pages, room up to 32 KB) decides when a
minor collection runs; the same mea configuration on the 32-bit 4 kB host
ran 303 minor collections on dl30 and 839 on alloc30 where the device ran
103 and 277 (`logs/host32-verify*.txt`, one host run; cause not traced
further).

## 4. Young space and aging (C6, mode me with tails as waste, 3 runs each) [measured]

Young space fixed at 1, 2 or 4 pages (`TOIT_SANDBOX_GC_YOUNG_KB` 4/8/16)
or left to the policy (y0, as in section 3), aging 0/25/50 % of a page;
summed over the six trusted workloads (`logs/summary-sweep.md`,
`logs/table-c6sweep.md`):

| config | 6-workload GC Mcyc (x gen) | sum of peaks KB | min free KB | longest ms | dl90 failed runs | gc-strings Mcyc |
|---|---:|---:|---:|---:|---:|---:|
| x-gen | 907 (1.00) | 436 | 17 | 14.9 | 3/3 | 23 |
| x-comp | 3787 (4.18) | 484 | 26 | 32.4 | 0/3 | 38 |
| x-minor | 1739 (1.92) | 604 | 14 | 34.0 | 3/3 | 40 |
| x-minora | 1676 (1.85) | 524 | 9 | 33.6 | 3/3 | 40 |
| x-ms | 1509 (1.66) | 672 | 11 | 34.1 | 3/3 | 40 |
| x-msa | 1316 (1.45) | 588 | 10 | 35.0 | 0/3 | 40 |
| x-me | 895 (0.99) | 768 | 15 | 35.0 | 0/3 | 40 |
| x-mea | 968 (1.07) | 668 | 19 | 33.4 | 0/3 | 40 |
| x-me-y0a25 | 934 (1.03) | 608 | 22 | 33.2 | 0/3 | 40 |
| x-me-y1a0 | 2275 (2.51) | 736 | 19 | 29.5 | 0/3 | 80 |
| x-me-y1a25 | 1591 (1.75) | 644 | 18 | 29.6 | 0/3 | 49 |
| x-me-y1a50 | 2475 (2.73) | 572 | 18 | 34.2 | 2/3 | 68 |
| x-me-y2a0 | 1528 (1.68) | 728 | 19 | 31.8 | 0/3 | 46 |
| x-me-y2a25 | 1150 (1.27) | 644 | 18 | 29.2 | 0/3 | 48 |
| x-me-y2a50 | 1151 (1.27) | 616 | 21 | 33.9 | 0/3 | 40 |
| x-me-y4a0 | 1414 (1.56) | 656 | 10 | 33.4 | 0/3 | 40 |
| x-me-y4a25 | 1164 (1.28) | 568 | 13 | 33.2 | 2/3 | 40 |
| x-me-y4a50 | 1246 (1.37) | 560 | 13 | 32.3 | 3/3 | 40 |

(x-me is y0 aging 0 without tails as waste; x-mea is y0 aging 50 with
them; "longest" is the longest single collection over the six workloads.)

- A fixed young space of 1-4 pages costs 1.3-2.7x the C++ collector's
  cycles: a minor collection has a large fixed cost (tables, roots,
  nodes, the card scan of every old page, the mark bits) that a small
  young space pays too often: with a one-page young space a minor
  collection of alloc30 costs about 310 kcycles (me-y1a0: 409 Mcyc for
  1,314) where the C++ collector's one-page scavenge costs 58 (98 Mcyc
  for 1,684). The policy's young space (y0: the
  growth target and the room) is the cheapest everywhere.
- Aging 25 at y0 (`x-me-y0a25`) is the best trade-off measured: 934 Mcyc
  (1.03x the C++), peak sum 608 KB (C++ 436: 1.39x; me 768, mea 668), the
  most free memory at a collection (22 KB), dl90 fits; per workload 0.56x
  (alloc30) to 1.32x (alloc20x3), wall -6 % to +7 %.
- Aging 50 with 4 pages (and y1a50, y4a25 partly) lost dl90 (out of
  memory in 2-3 of 3 runs): aged pages are held young while the old space
  is near the limit.

## 5. RAM and firmware size [measured]

**The collector's tables per heap** (GCDEV `tables`, the most a heap held;
`TOIT_SANDBOX_GC_GEN_ROOM=256`): compacting alone 1.0-1.4 KB (5 words per
page, 2 per root, 6-8 per finalizer node); the minor modes 4.0-5.0 KB; with
aging 5.0-6.0 KB (the slot buffer, 1 KB more). That is per heap: the
system process, every container and every spawned process (alloc20x3:
four heaps, 12.6-15.5 KB). The minor collection's part is
`5 nf + 4 no + 2 roots + 2 room + 6-8 per node` words plus the old-page
arrays (2 words per old page, at least 16); `room` is the slot buffer and
the root array's room for gathered slots: the hosts' default 4096 words
would be 32 KB per heap at 32 bits, impossible here. With 256 words a full
buffer made 15-21 of about 600 minor collections per 3 dl runs fall back to
a full collection (2.5-3.5 %; none in the other workloads). The card
table needs nothing new: it is GcMetadata's remembered set, allocated in
every build (the C++ collector uses it). The C++ collector needs the VM's
spare chunk (4 KB) instead.

**Firmware (classic ESP32, `scripts/sizes.sh`; f2 = the default build):**

| build | toit.bin | flash text+rodata | IRAM | static DRAM |
|---|---:|---:|---:|---:|
| f2 (default; base a789d2578 identical) | 1,464,160 | 1,258,988 | 129,514 | 57,748 |
| f2rgcall (compacting, ALL) | 1,475,376 (+11,216) | 1,270,036 | 129,514 | 58,132 (+384) |
| xn-ms (EXPERIMENT: minor + sweep + evacuate linked) | 1,491,088 (+26,928; +15,712 over f2rgcall) | 1,285,672 | 129,514 | 58,388 (+640) |
| f2st / f2stall / x-ms (with the GCDEV statistics) | +1,232 / +1,360 / +1,424 over the same without | | 129,514 | +16 |

No IRAM change (the collector runs from flash). The experimental build
fits the 0x1a0000 app partition with 12 % free; with Jaguar about 20 KB of
the 1,703,936 B margin would remain (estimate from gc-all-device's Jaguar
size, not built). Which host-only speed features would matter: the full
collections dominate the proved modes' cycles on dl30-dl90 (two thirds of
me's dl60 cycles); `mark-scan` (the mark walk by words) and `fused-slide`
(one walk for update and slide) speed exactly those; `page-guess`,
`page-shift`, `page-bounds`, `page-bracket` speed the page lookup, which on
heaps of at most 40 pages is a binary search of 5-6 steps; `large-mark-stack`
(1024 entries against 64) costs 4 KB of stack-like memory per collection.
None was enabled (none was needed to build); not measured.

## 6. The device perfbench set (C6, 3 runs each) [measured]

`progs/suite/perfbench.toit` with its provider container (the earlier
device rounds' set), as the boot container WITHOUT the ballast (about
250 KB free on the C6: more room than a classic ESP32 has). Per benchmark
the median over the 3 runs of the per-run medians (gen: us; the others:
against gen); the per-run medians of every configuration lie within 1 %
of each other. Last rows: the perfbench and provider heaps' collections
and GC Mcyc (`logs/perf-c6.txt`, `logs/perf-c6.md`).

| bench | gen | comp | minor | ms | msa | me | mea | me-y0a25 |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| rpc-200 | 311630 | 1.01 | 1.02 | 1.00 | 1.02 | 1.02 | 1.00 | 1.00 |
| rpc-echo-50 | 92105 | 0.97 | 1.03 | 0.98 | 1.04 | 0.99 | 0.99 | 0.98 |
| yield-2k | 20526 | 1.05 | 1.04 | 1.07 | 1.06 | 1.03 | 1.01 | 1.01 |
| tasks-1k | 266347 | 1.00 | 1.00 | 1.00 | 1.00 | 1.01 | 1.00 | 1.00 |
| tison-2k | 86434 | 0.96 | 0.98 | 0.92 | 0.96 | 0.91 | 0.98 | 0.98 |
| json | 266389 | 0.92 | 0.92 | 0.90 | 0.91 | 0.90 | 0.91 | 0.90 |
| json-encode-30 | 95425 | 0.98 | 0.99 | 0.99 | 0.99 | 0.96 | 0.99 | 0.98 |
| json-decode-30 | 138584 | 0.94 | 0.96 | 0.94 | 0.95 | 0.94 | 0.95 | 0.95 |
| map-set | 141592 | 0.80 | 0.84 | 0.78 | 0.82 | 0.81 | 0.82 | 0.81 |
| map-int-1k | 66225 | 0.86 | 0.87 | 0.82 | 0.83 | 0.82 | 0.88 | 0.86 |
| set-str-1k | 39608 | 0.84 | 0.84 | 0.82 | 0.82 | 0.81 | 0.75 | 0.74 |
| interp-1k | 17157 | 1.00 | 1.02 | 0.95 | 0.95 | 0.95 | 0.98 | 0.95 |
| strings | 146451 | 1.00 | 1.02 | 1.00 | 1.03 | 0.97 | 1.02 | 1.02 |
| gc-n | 1295 | 0.10 | 0.11 | 0.10 | 0.10 | 0.10 | 0.10 | 0.10 |
| gc-Mcyc | 200.413 | 0.26 | 0.29 | 0.19 | 0.22 | 0.20 | 0.25 | 0.24 |

With room, every proved mode collects a tenth as often as the C++
collector and spends 0.19-0.29x its GC cycles; the allocation-heavy items
run 8-25 % faster (map-set, map-int, set-str, json), the rest within
-9 % / +7 %. This is the opposite of gc-all-device's classic-ESP32 result
for the compacting collector (perfbench 1.20-1.60x slower) and is not a
contradiction of section 3: here the trusted heaps' room (up to 32 KB
between collections) is available; under a classic ESP32's memory
(section 3) it is not. On a classic ESP32 these items need the runs of
section 10.

## 7. Soaks (C6, 15 minutes each, one per configuration) [measured]

The gendrv list again and again for 15 minutes on one boot
(`progs/gendrv/gendrv-c6-soak.toit`; includes the untrusted gcload
worker with its RPC loop each round; `logs/soak-c6.txt`):

| config | rounds | workloads | failed (not dl90) | dl90 failed | faults | GC Mcyc per round | longest ms | least free / least largest block at a collection (KB) | free after the last round (KB) |
|---|---:|---:|---:|---:|---:|---:|---:|---|---:|
| gen | 17 | 153 | **8 (dl60, out of memory)** | 17 of 17 | 0 | 1,239 | 20.9 | 15.0 / 4.0 | 85 |
| me | 14 | 126 | 0 | 0 of 14 | 0 | 1,846 | 47.3 | 13.3 / 3.3 | 116 |
| mea | 15 | 135 | 0 | 5 of 15 | 0 | 1,710 | 48.0 | 16.9 / 4.0 | 118 |
| me, aging 25 | 15 | 135 | 0 | 3 of 15 | 0 | 1,737 | 47.7 | 16.0 / 3.4 | 121 |

No crash, panic, reset or FATAL in any soak. With the C++ collector dl60
ran out of memory in 8 of 17 rounds after the first few (the system's
free memory after a round fell from 118 to 89 KB over the soak, its
largest block stayed at 56 KB); with the proved modes it never did, and
dl90 fit in most rounds. The free memory after a round falls by about
2 KB per round with every collector (118 -> 89 KB with gen, 145 -> 120 KB
with me): not the collector's (not investigated). The GC cycles per round
are not comparable between gen and the others: gen's dl90 fails at once
and its dl60 fails in half the rounds.

## 8. Verify mode [tested]

The heap verify mode (`TOIT_SANDBOX_GC_VERIFY`) is host-only code
(`#ifndef TOIT_EMBEDDED` in the glue) and does not exist on devices, so the
pass ran on the 32-bit host with 4 kB pages (`tools/host-small-pages.sh`'s
configuration plus the four proved-collector options,
`scripts/host32-build.sh`) with the device knobs (`GEN_ROOM=256`, aging 50
+ tails as waste where the configuration has them; `scripts/host32-verify.sh`):
the gendrv workloads (device-load 30 and 60, alloc 30, steady 40, alloc
20 x 3, service 20 x 2, gcload strings and worker untrusted) in the modes
comp, minor, minora, ms, msa, me, mea and ms with a one-page young space
and aging: **64 of 64 runs passed** (36,829 minor collections, 23,553 of
them aged, and 16,925 full ones checked before and after; no FATAL, no
verify failure; `logs/host32-verify.txt`, `host32-verify-msy1.txt`).

## 9. The answer

**On a device-size heap the host proxy's first conclusion holds, its
second only in part.** Measured on the ESP32-C6 with a classic ESP32's
free memory (the classic boards were not connected):

1. The proved compacting collector alone is not the right device collector
   for allocating programs: 3.1-11x the C++ collector's GC cycles
   (4.2x summed), +18 % to +49 % wall time, under memory pressure. Holds.
2. A generational mode is worth having, but only the evacuating one
   reaches the C++ collector: me 0.99x and mea 1.07x of its GC cycles
   summed over the six trusted workloads (0.55-1.84x per workload), me
   with aging 25 1.03x; the sweep mode 1.45-1.66x, compacting + minor
   1.85-1.92x. The proxy's 0.19-1.0x "on every workload" does not hold:
   the multi-process small heaps (alloc20x3, service20x2) stay at
   0.9-1.8x, and the sandboxed heaps (16 KB quota) never run a minor
   collection and cost 1.4-1.7x in every proved mode.
3. Pauses are the regression the proxy did not show: the proved modes'
   longest collection is 5.5-10 ms on the small workloads and 19-47 ms on
   30-90 KB live sets, 1.3-3.7x the C++ collector's (2.3-3 ms scavenges,
   9-21 ms old-space compactions).
4. Memory: peak heap 1.0-2.1x the C++'s (aging 25: 1.39x summed); the
   least free system memory at a collection is as good or better
   (15-30 KB against 17-25 KB), and the proved modes fit a live set the
   C++ collector does not (90 KB in about 128 KB free).
5. Firmware: +15.7 KB flash over the compacting build (+26.9 KB over the
   default), +256 B static DRAM, no IRAM; the collector's tables 4-6 KB
   per heap (compacting alone: 1-1.4 KB).

**Recommended device defaults, under the texts in force since 2026-12-19**
(T1/T2 with aging, SMALLHEAPS.md 5.2/5.6, and the sweep/evacuate verdicts):
the evacuating combined mode (`rust-minor-evacuate-all`), aging at **25 %**
of a page, tails as waste **on**, the young space left to the trusted
heaps' growth policy (no fixed young-space size: 1, 2 and 4 pages cost
1.27-2.73x), slot room **256 words** (1 KB; 2.5-3.5 % fallbacks on the
largest live sets). Not before: the pause regression (item 3) needs an
owner's decision or the full collection's speed features (section 5),
and the classic ESP32 runs of section 10.

## 10. Failures, and what remains

- No crash, panic, reset, FATAL or verify failure in any device run
  (24 + 30 gendrv boots, 24 perfbench boots, four 15-minute soaks) or
  host verify run. Out of memory (exit 1, by design): dl90 with the C++
  collector, minor, minora and ms in every run, with me-y1a50 and
  me-y4a25 in 2 of 3, me-y4a50 in 3 of 3.
- One build-time defect found and fixed in my own measurement code: ESP-IDF's
  heap_caps local-minimum monitor faults with the VM's allocator
  (cmpctmalloc: a store fault in `multi_heap_reset_minimum_free_bytes` on
  the C6); GCDEV records the least largest free block instead.
- NOT done: any run on a classic ESP32 (the rig boards were absent the
  whole session). To do on the rig: `scripts/fw-gen.sh x-gen x-comp x-me
  x-mea x-me-y0a25` (TARGET=esp32), then `scripts/run-gen.sh b1 esp32
  <configs>` and the same on b2 (the driver without ballast:
  `progs/gendrv/gendrv.toit`), the perf kind likewise, and the
  `soak` kind (`progs/gendrv/gendrv-soak.toit`, no ballast).
- Not measured: the host-only speed features on a device (section 5);
  the soak with WiFi; a pause bound.

## 11. Checks

- Default device build unchanged: `scripts/cmp-loaded.sh f2base f2` at
  b0e02ad1a and again at 7ecffc5f3: 16 loaded sections identical,
  `.flash.appdesc` differs in the git-describe string only.
- `verified/check.sh --only no-python,epoch,epoch-self-test,contracts,layout-device`:
  passed (`logs/check-sections.log`); no epoch input changed (`heap.h`,
  `two_space_heap.h` are reviewed non-inputs).
- `verified/cxx/annotated/render.sh --check`: ok. `run.sh --quick
  heap-quota-rust` (the jobs that extract `src/sandbox_gc.cc`): 33 ok.
  `run.sh --quick gc-rebuild`: 14 ok, 8 FAIL with a parsing error in
  `gc-rebuild-sweep*` (`use of undeclared identifier
  'rust_sweep_cycle_next'`): PRE-EXISTING on the base (that function came
  with bfaefb8a4, gc/gen-sweep, and the harness has no stub for it); not
  touched here (the harnesses are out of this work's scope). The full
  `run.sh --quick gc-` did not finish within 50 minutes next to other
  agents' slow runs.
- The host preprocessed text of `src/heap.cc`, `heap.h`,
  `two_space_heap.h` is unchanged (every addition is under
  `TOIT_GC_DEVICE_STATS` or `TOIT_ESP32`); `src/sandbox_gc.cc` changes on
  hosts only by the three casts in print statements.
- Verify-mode pass: section 8. Nothing under `verified/` changed but this
  file and `verified/CMakeLists.txt`; no proof, no trusted text.

# Stage 2: where the time goes, and the pause (branch `gc/gen-device-pause`)

Branch `gc/gen-device-pause` from `gc/gen-device` (db5eca318), a SIDE
branch; every trusted text it relies on was PROPOSED (in force since
2026-12-19), none changed or added; no proof, statement or model-checker
harness changed. Durable
copy, scripts, programs and logs: `opentoit-sandbox-artifacts/gc-gen-device/pause/`
(`README.md` there lists them). Board: the ESP32-C6 again (by-id path,
`scripts/guard.sh` before every flash, full erase, no WiFi, no flash dump;
the earlier stage's procedure made none); the classic-ESP32 and S3 rig
boards were absent at every check (`/dev/ttyEsp32*` missing). Same
ballast (128 KB free), same workloads, same slot room (256 words).

## 12. Per-phase cycles on the device [measured]

**Instrumentation.** Committed, under Kconfig `TOIT_GC_DEVICE_STATS` only
(default off; the default firmware is unchanged, section 17):
`toit_gc_tick(P)` (`src/heap.cc`) ends the running phase and starts phase
`P` (`src/heap.h`, `DEVICE_PH_*`; per core, cycle counter); `ObjectHeap::gc`
opens the first phase, closes the last and adds them up per kind: per heap
at its death a `GCPH` line per kind (phase sums, and the phases of the
longest collection with the heap's used bytes after it), a `GCBIN` line
(full collections by used bytes after them, 16 KB bins: count, mean,
longest) and a `GCMINOR` line (young pages, old pages, survivor bytes,
roots, gathered slots, kept pages, summed). The glue ticks its own phases
(17 three-line `#ifdef TOIT_GC_DEVICE_STATS` blocks in `src/sandbox_gc.cc`).
The collectors' inner phases come from a MEASUREMENT-ONLY patch, never
committed, applied by `scripts/fw.sh` to its build copy (`xp-` builds;
`scripts/mkpatch.sh` writes it: `crate::tick` calls at the phase
boundaries of `entry.rs`'s C entries, `collect_ip`, `finish`, `collect_sw`,
`collect_ev`, `minor_collect`, and `toit_gc_tick` calls in the C++
collector's `do_scavenge`, `perform_garbage_collection`, `sweep_heap`,
`compact_heap`; the second version also splits the minor collection's
glue: phases 9/10 below). A tick costs a call and a counter read (about
20 cycles; under 30 per collection).

Phases: *glue before* = the policy, page and root counting, the tables
(page table sorted, metadata words, old-page tables, roots, nodes);
*checks* = the C entry, `check_ftab`, `check_octx`, `check_pages_high`,
`make_lk`; *gather* = the card scan (C++: the remembered-set visit);
*trace* (C++ scavenge: the copy loop; C++ old space: the scavenge's copy
and the mark); *places* (C++: destinations); *update* (C++: the fix-up of
new space and roots); *slide* (C++: the compacting visitor, which moves
and fixes old objects; with `fused-slide`: update and slide in one walk);
*nodes*; *sweep*; *copy* (evacuation); *scatter* (minor; evacuation:
seal); *glue after* = roots written back, verdicts, sentinels, mark bits
cleared, page list, freed pages, cards, the old-page tables, the rest.
For the C++ rows *glue before* includes the roots (`iterate_roots`).

Mean kilocycles per collection, configuration `me` (the evacuating
combined mode, policy young space, no aging), 3 runs, and the C++
collector (`gen`), 3 runs; `me-y1` is `me` with a one-page young space
(`logs/phtable-main.md`):

| config | workload | kind | n | kcyc | glue before | checks | gather | trace | places | update | slide | nodes | sweep | copy | scatter | glue after |
|---|---|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| me | steady40 | minor | 404 | 92 | 10.5 | 1.8 | 9.5 | 9.7 | 33.5 | 9.0 | 3.0 | 0.1 | | | 0.7 | 14.1 |
| me | alloc30 | minor | 643 | 175 | 23.9 | 5.2 | 15.3 | 23.4 | 55.1 | 20.2 | 11.3 | 0.5 | | | 1.0 | 18.9 |
| me | dl60 | minor | 455 | 333 | 19.7 | 3.3 | 26.2 | 101.6 | 62.1 | 62.0 | 38.6 | 0.2 | | | 1.3 | 18.0 |
| me-y1 | steady40 | minor | 1506 | 57 | 10.1 | 1.5 | 12.1 | 6.7 | 9.6 | 5.9 | 1.0 | 0.1 | | | 0.7 | 9.8 |
| me-y1 | alloc30 | minor | 3942 | 122 | 23.0 | 5.3 | 14.3 | 19.7 | 18.1 | 16.7 | 8.7 | 0.1 | | | 0.8 | 14.8 |
| me-y1 | dl60 | minor | 3246 | 180 | 17.6 | 3.2 | 24.5 | 41.2 | 16.8 | 38.4 | 21.8 | 0.1 | | | 1.0 | 15.0 |
| me | dl90 | compact | 86 | 6588 | 16.3 | 3.6 | 0.5 | 3163 | 672 | 1609 | 1091 | 0.9 | | | | 33.6 |
| me | dl60 | compact | 44 | 4623 | 17.9 | 4.5 | 4.9 | 2166 | 531 | 1109 | 751 | 0.7 | | | | 38.7 |
| me | dl60 | sweep | 71 | 2359 | 22.2 | 4.8 | 11.6 | 2056 | | | | 1.1 | 227 | | | 36.0 |
| me | dl30 | evacuate | 29 | 2449 | 216.1 | 5.0 | 7.4 | 1333 | | 570 | | 0.8 | 149 | 75.4 | 1.6 | 91.5 |
| me | gc-worker | compact | 4114 | 315 | 13.1 | 2.3 | 0.0 | 95.8 | 41.0 | 88.2 | 58.7 | 2.6 | | | | 13.4 |
| gen | steady40 | scavenge | 1707 | 29 | 17.8 | | 6.7 | 1.7 | | | | 1.0 | | | | 1.6 |
| gen | alloc30 | scavenge | 5052 | 64 | 31.3 | | 15.2 | 7.5 | | | | 2.5 | | | | 7.9 |
| gen | dl60 | scavenge | 4941 | 86 | 19.8 | | 30.7 | 31.0 | | | | 1.0 | | | | 3.1 |
| gen | dl60 | mark-compact | 177 | 2082 | 6.5 | | 37.0 | 1037 | 61.8 | 26.0 | 897 | 0.9 | | | | 16.1 |
| gen | dl90 | mark-compact | 18 | 2623 | 10.7 | | 24.5 | 1282 | 68.7 | 19.2 | 1204 | 1.1 | | | | 13.3 |
| gen | dl90 | mark-sweep | 33 | 1345 | 11.0 | | 32.4 | 1199 | 51.2 | | | 0.8 | 47.0 | | | 3.8 |
| gen | gc-worker | mark-compact | 2685 | 204 | 17.6 | | 7.5 | 85.7 | 4.8 | 25.1 | 58.0 | 1.8 | | | | 3.0 |

**Full collections, same used size** (`GCBIN`, mean kcyc per collection
by the heap's used bytes after it; `logs/bins-*.md`): 16-32 KB: C++
mark-compact 1,134, proved compaction 2,177-2,284 (1.9-2.0x), sweep 1,259,
evacuation 2,002; 48-64 KB: 2,035 against 4,187-4,518 (2.1-2.2x), sweep
2,366 (1.16x); 64-80 KB: 2,435 against 4,975-5,177 (2.1x); 80-96 KB:
3,136 against 6,311-6,598 (2.0-2.1x); a sweep at 96 KB 4,053 against the
C++ mark-sweep's 1,752 (2.3x). Per phase at 80-100 KB: the proved trace
3,163 kcyc against the C++ scavenge-and-mark's 1,282 (2.5x at about the same
used size), places + update + slide 3,371 against the C++'s
destinations + compaction 1,292 (2.6x).

**The longest collections** are compactions at the heap's limit, every
time: dl90 7,488 kcyc (46.8 ms) at 103 KB used, dl60 5,514 (34.5 ms) at
79 KB, dl30 3,020 (an evacuation at 52 KB) / 2,282 (a compaction at
28 KB); on the small trusted workloads 1.1-2.2 Mcyc (7-14 ms): an
evacuation (alloc30, at 18 KB: 415 kcyc of it the glue's target pages),
compactions (steady40, alloc20x3, service20x2); trace is half of each,
update + slide a third. The C++ collector's longest: its mark-compacts on
dl30-dl90 (1.5-3.3 Mcyc, 9-21 ms), elsewhere old-space collections of small heaps (0.2-1.2 Mcyc).

**The minor collection** (the `me` rows; `GCMINOR`): with the policy's
young space it collects 2-6 young pages; the one-page minor collection
(`me-y1`) costs 57 kcyc with almost no survivors (steady40: 58 B), 122
with 0.5 KB (alloc30), 180 with 3.2 KB (dl60). Its parts:
- *fixed, glue*: 20-40 kcyc (glue before 10-24, glue after 10-19: root
  counting and recording, the tables, the page list, freeing pages, the
  cards, the timestamps), the C++ scavenge's set-up and roots cost 18-31;
- *fixed, proved*: the checks (1.5-5), and per young page whatever its
  occupancy: places 9.6-18 (the walk of a page's 1,024 mark bits one bit
  at a time; `mark-scan` cuts it, section 13), update and slide at least
  6-7;
- *per old page*: gather 9.5-31 (0.7-1.8 kcyc per old page: every old
  page's card bytes, and each dirty page walked from its start; the C++
  remembered set costs the same: 7-31);
- *per survivor*: trace + update + slide about 32 kcyc per KB of
  survivors (dl60: 101 kcyc for 3.2 KB).
So a one-page minor collection is 1.9-2.1x a one-page scavenge (alloc30
122 against 64, steady40 57 against 29, dl60 180 against 86); the old
estimate "310 against 58" (section 4) divided all GC cycles, full
collections included, by the minor collections.

**Where `me` spends its GC cycles** (6 trusted workloads, 3 runs): minor
collections 34 %, full collections 66 % (sweeps 38 %, compactions 20 %,
evacuations 8 %); of the full collections' cycles the trace is 66 %.

## 13. The proved speed features on the device [measured]

`TOIT_SANDBOX_RUST_GC_EXPERIMENT_FEATURES` (Kconfig string, depends on the
experiment option; `toolchains/idf/components/toit/CMakeLists.txt` passes
it, `verified/CMakeLists.txt` checks each word against the seven crate
features and appends `toit_gc/<feature>` to the staticlib's Cargo
features only when the experiment is on). The default device staticlib is
byte-identical (section 17). Each feature selects proved code; none
changes a proved statement. Verus verifies the crate with none and with
all seven features (`check.sh`); a device subset is a configuration of its
own, so the two subsets used below were verified here with
`scripts/verus-subset.sh` (a copy of `check.sh` with another feature list,
in `build/tmp`): without `large-mark-stack` (six features) 949 verified,
0 errors at 32 bits (`logs/verus32-all6.log`); `mark-scan` + `fused-slide`
+ `page-bounds` 949 verified, 0 errors at 64 and 32 bits
(`logs/verus-msfspd.log`).

**Target code.** The C6 build is `riscv32imac` (no Zbb): `trailing_zeros`
compiles to the de Bruijn sequence (`x & -x`, `mul`, shift, a byte table
in flash; no `__ctzsi2` call). The classic ESP32's Rust target compiles it
the same way (`mull` + table; no `nsau` in the collector).

Mean kcyc per collection of chosen cells, `me` with each feature (2 runs;
`me` and all six 3 runs); the dl90 compaction's phases; the longest
collection of the configuration (`logs/featcmp-*.md`):

| config | alloc30 minor | steady40 minor | dl60 minor | alloc20x3 minor | dl60 compact | dl90 compact | dl60 sweep | dl30 evacuate | dl90 compact: trace / places / update+slide | dl60 sweep: trace / sweep | longest ms |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| me | 175 | 92 | 333 | 141 | 4623 | 6588 | 2359 | 2449 | 3163 / 672 / 2699 | 2056 / 227 | 46.8 |
| + mark-scan | 137 | 66 | 291 | 115 | 4507 | 6422 | 2296 | 2397 | 3148 / 578 / 2639 | 2010 / 210 | 45.6 |
| + fused-slide | 178 | 93 | 328 | 141 | 4462 | 6267 | 2366 | 2459 | 3162 / 700 / 2346 | 2060 / 230 | 44.9 |
| + page-guess | 177 | 91 | 342 | 141 | 4905 | 7038 | 2481 | 2602 | 3423 / 675 / 2882 | 2178 / 224 | 50.2 |
| + page-shift | 175 | 91 | 339 | 139 | 4758 | 6734 | 2408 | 2499 | 3253 / 676 / 2750 | 2100 / 232 | 47.8 |
| + page-bracket | 174 | 88 | 341 | 141 | 5118 | 7275 | 2599 | 2642 | 3526 / 687 / 3006 | 2292 / 228 | 51.7 |
| + page-bounds | 182 | 87 | 292 | 143 | 3984 | 5604 | 2065 | 2129 | 2704 / 687 / 2154 | 1759 / 230 | 38.4 |
| + all six | 137 | 57 | 240 | 120 | 3686 | 5393 | 2042 | 2106 | 2696 / 584 / 2055 | 1751 / 212 | 36.9 |
| + all seven | 134 | 55 | 208 | 120 | 2909 | 4206 | 1297 | 1655 | 1546 / 582 / 2021 | 1007 / 215 | 29.3 |

Sums over the six trusted workloads (GC Mcyc, x the C++ collector's 889; 3 runs): `me` 852 (0.96x), all six 745 (0.84x), all seven 578 (0.65x); longest collection (trusted / all workloads) 34.5 / 46.8 ms, 26.2 / 36.9, 20.7 / 29.3 (C++: 15.9 / 20.7); dl90 (90 KB live): 246, 199, 150 Mcyc (`logs/summary-single.md`).

Reading it:
- `mark-scan` (the next mark bit by `trailing_zeros`, the sweep's walk
  decoupled): places -55 to -68 % in a minor collection (the per-page walk
  of section 12), so the minor collection -13 to -28 %; full collections
  -2 to -3 %.
- `fused-slide`: update + slide -13 % (dl90), compaction -5 %; nothing
  else.
- `page-bounds` (a per-collection lookup argument; outside-heap words
  decided with two compares): trace -15 %, update + slide -20 %,
  compaction -14 to -15 %, sweep -12 %, evacuation -13 %, the longest
  collection 46.8 -> 38.4 ms. The biggest gain of the six.
- `page-guess` (`(w - s0) / pb`: a division, 33+ cycles on this core),
  `page-shift` (meant for the guess; alone +2-3 %) and
  `page-bracket` alone make every full collection 2-10 % slower: on heaps
  of at most 40 pages the binary search they replace is short. With
  `page-bounds` they matter less (all six against `page-bounds` alone:
  compaction -4 to -7 %, carried by `mark-scan` and `fused-slide`).
- `large-mark-stack` (1,024 mark-stack entries against 64), on top of
  the six: the trace -43 % (dl90 compaction 2,696 -> 1,546 kcyc; the dl60
  sweep's 1,751 -> 1,007), compaction -21 %, sweep -36 %, evacuation
  -21 %, the longest collection 36.9 -> 29.3 ms. On these heaps the
  64-entry stack overflows and the trace rescans: the rescans were about
  40 % of the trace's cycles [inferred from the difference; overflows were not counted]. The largest gain, and the only one
  that costs RAM (below).
- Firmware (classic ESP32, `xn-` builds without statistics, against
  `xn-me`, 1,491,216 B toit.bin): mark-scan +464 B, fused-slide -144,
  page-guess +224, page-shift 0, page-bracket +256, page-bounds +1,424
  (+16 B static DRAM), all six +2,240 (+16 B DRAM), all seven +2,480; no
  IRAM change. C6: all six +2,208 B, all seven +2,464, mark-scan +528.
- RAM per heap: none of them (no table grows; `page-bounds`' lookup
  argument is a few words on the collecting thread's stack, as are the
  others' locals). `large-mark-stack` costs no RAM per heap either: its
  mark stack is an array in the trace's frame on the collecting thread's
  stack (4 KB against 256 B). Collections run on the scheduler threads
  (one per core, 8 KB stacks each, `Scheduler::start_thread`), so the cost
  is 3.75 KB more stack depth on each of them: measured on the C6, the scheduler thread's least free stack fell from 4,144 B (64 entries) to 640 B (`GCDEV stack_free`, section 16): without growing those stacks by 4 KB each (two on a classic ESP32: 8 KB of RAM) it is not safe to take.

## 14. The minor collection's fixed cost, and glue cuts [measured]

Finer glue phases (second patch version: 9 = roots and nodes counted, the
tables reserved; 10 = roots and nodes recorded, the running stack found;
*tables* = the page and old-page tables alone), one-page young space
(`me-y1a0`, 2 runs), mean kcyc per minor collection:

| workload | old pages | kcyc | pre | page + old tables | count | record | checks | gather | apply | mark bits | pages | post |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| steady40 | 13.9 | 62 | 2.9 | 2.2 | 2.4 | 2.1 | 2.5 | 12.1 | 1.5 | 0.5 | 6.7 | 3.2 |
| alloc30 | 8.0 | 122 | 6.3 | 5.4 | 5.7 | 4.3 | 4.4 | 14.3 | 3.7 | 0.8 | 6.4 | 6.4 |
| dl60 | 21.0 | 181 | 4.7 | 4.8 | 3.6 | 3.1 | 3.7 | 24.8 | 2.1 | 0.4 | 9.1 | 4.2 |
| dl90 | 26.5 | 186 | 4.7 | 6.2 | 3.5 | 3.3 | 3.6 | 31.6 | 2.1 | 0.3 | 10.8 | 4.1 |

So the glue is 25-35 kcyc of a minor collection (15-45 %): about 2-6 for
each of the policy, counting, recording, writing back and the rest, the
page list and the cards growing with the old pages (0.3 kcyc per old
page). Which of the brief's candidates exist:
- *Tables rebuilt at every minor collection*: the page table (one young
  page: nothing to sort), the old-page tables (`rust_gen_old_tables`: four
  words per old page and a heap sort of their starts, 1-4 kcyc) and the
  root and node arrays (counted, then recorded: two root walks, 5-13
  kcyc). They could persist only with a model-checked invariant that they
  equal what the rebuild would write (`gen-glue-old-tables` checks the
  rebuild).
- *The card scan over all old pages' cards*: it is proved code
  (`gscan::gather`, 12-32 kcyc), not glue; the glue's own pass over the
  cards is the clearing after the collection (in *pages*).
- *Per-collection allocation or zeroing of buffers*: none in the steady
  state: the tables are the heap's and grow only (`rust_gen_reserve`), the
  slot buffer is zeroed only over the entries the scan wrote (aging).
- *Mark-bit clearing over the whole heap*: not done; the glue clears the
  young pages' bits only (0.2-1.2 kcyc).
- *check_ftab / sorting*: `check_ftab` is proved code (in *checks*, with
  the derivation: 1.5-7 kcyc); the sort is the old pages' heap sort.

Two cuts that are glue-only and obviously sound, implemented under the
experiment option behind `TOIT_SANDBOX_GC_CUTS=1` (default off; host text
unchanged):
1. `rust_gen_old_tables` (extracted for `gen-glue-old-tables`): the
   sorted starts by insertion sort instead of `rust_gen_sort_words`' heap
   sort (the same sorted array; the old pages are mostly in address
   order). Measured: page + old tables 4.8-6.2 -> 2.3-2.4 kcyc on dl60 /
   dl90 (`me-y1a0@c`).
2. `TwoSpaceHeap::rust_gen_clear_cards` (extracted for the card-clearing
   jobs): the dirty test a word of card bytes at a time (`memcpy` into a
   word). Measured: *slower* on the C6, pages 9.1-10.8 -> 13.2-15.7 kcyc
   (`memcpy` of an unaligned-typed pointer on a core without unaligned
   loads: byte loads or a call); as written it is not a cut.
Net per minor collection: +1 to +3 % (`me-y1a0@c` against `me-y1a0`: 123
against 122, 184 against 181, 187 against 186; with the policy's young
space `me-y0a25@c` 0-+10 %). Whole-workload GC totals of 2-run
configurations move by up to 15 % with the number of collections (the
trusted heaps' growth policy depends on time); the per-collection means
are the comparison. **Glue cuts do not pay**: the largest possible one
(both root walks, the tables, the cards) is 20-30 kcyc, below what
`mark-scan` alone takes off (section 13). The hosts' conclusion
(SMALLHEAPS.md (e): under 5 %) holds on the device too. Model-checker
coverage if they were kept: `gen-glue-old-tables` and the card-clearing
job would need the cut paths (`rust_gen_cuts()` true).

What the minor collection's fixed cost is, then (the one-page rows above;
the features for the per-page part): the glue 25-35 kcyc; the checks 2-7; the card scan 0.9-1.8
kcyc per old page (12-32 at 8-27 old pages; the C++ remembered set: 7-31);
places + update + slide about 7 per young page with the features (alloc30, all seven: 35 kcyc over 5.2 young pages, 0.5 KB survivors); then the
survivors. The C++ scavenge's fixed part (set-up, roots, remembered set)
is 25-50 kcyc.

## 15. Sandboxed heaps under a 16 KB quota [measured, analysed]

**Why no minor collection runs** (`GCGEN2` of the gcload worker's heap,
`me-y0a25`, one run): 1,157 full collections: 540 *page* (an old page's
tail was reopened at the quota, or a page was refused: the next
collection must be full, T2's fresh-page rule / E6), 447 *hard* (the
GC-and-retry protocol's second attempt, `attempts > 1`, or a cross-process
request: try-hard collections compact by the reviewed rule), 169
*limit*, 1 *off*; and the trusted provider's heap 210 full collections,
209 of them try-hard: the worker's try-hard attempts collect every other
process (`Scheduler::gc`, cross-process). The gate in
`TwoSpaceHeap::collect` (`max_external_allocation() >= TOIT_PAGE_SIZE`)
refuses a minor collection at the quota because without a page of room a
promoted page leaves no fresh page for the young space (T2), and the next
allocation reopens an old tail.

**What the in-force texts allow.** T2 lets a minor collection run when no
old page holds an object allocated since the last collection that ran
(E6, `rust_gen_minor_allowed`); with aging (SMALLHEAPS.md 5.2) the kept
page may stay young with allocation in its tail. Neither text ties a minor
collection to room under the quota. The quota rules do not either: a
minor collection adds no page (`heap-quota-rust`: "a minor collection adds
none"), and every refusal still follows the retry's try-hard compaction
(a minor collection can only be a first attempt). So a minor collection
at the quota is a policy change inside the texts, *when E6 holds*: not
after a tail reopening (the 540 *page* collections), not on try-hard
(447).

**Prototype** (`TOIT_SANDBOX_GC_QUOTA_MINOR=1`, experiment only, default
off; `TwoSpaceHeap::collect`): a sandboxed heap at its quota, aging on,
young space one page (the aged or the spare page), E6 holding: a minor
collection first. Measured (`me-y0a25@q`, 2 runs): 14 minor collections
in the worker's heap per run, none aged (the survivors filled more than
25 % of the page), so each promoted its page, the next allocation
reopened an old tail and the next collection was full anyway: full
collections 1,157 -> 1,157, gc-worker 440 -> 442 Mcyc, gc-strings 41 ->
41. **No gain**; not recommended.

**What it would take.** On a 3-4-page heap at its quota the old pages'
tails are where the allocation goes (the reopening is what lets the heap
use its last bytes before a refusal); a minor collection needs a young
page of its own, which at the quota means refusing the tail reuse, i.e.
collecting (and eventually refusing) earlier than the compacting
collector does. That would move the refusal point the quota rule fixes
("the refusal paths refuse at the compacting collector's step exactly",
GENSWEEP.md 8): not done. The gap at small quotas is the full
compaction's per-collection cost instead (gc-worker: 315 kcyc against the
C++ collector's 167-204 per collection at the same heap), which the speed
features close (section 16: gc-worker 1.08-1.09x, gc-strings 1.01-1.11x
with six or seven features, against 1.41x and 1.62x without).

## 16. Result: the best device configurations against the C++ collector [measured]

Two configurations, 3 runs each, against the C++ collector (`gen`, 3
runs); both the evacuating combined mode with aging 25 % and tails as
waste, the policy's young space, slot room 256 words (`me-y0a25`, the
earlier stage's recommendation):
- **A** = `me-y0a25` + `mark-scan`, `fused-slide`, `page-bounds` (a
  verified subset, section 13; no extra stack);
- **B** = `me-y0a25` + all seven features (the hosts' verified set;
  `large-mark-stack` needs 4 KB more stack per scheduler thread, below).

GC Mcyc per workload (median of 3; x the C++), `logs/summary-best.md`:

| config | dl30 | dl60 | dl90 | alloc30 | steady40 | alloc20x3 | service20x2 | gc-strings | gc-worker | 6 trusted | longest ms (6 / all) | sum of peaks KB |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| gen (C++) | 235 | 268 | 40* | 107 | 17 | 163 | 97 | 25 | 304 | 889 | 15.9 / 20.7 | 444 |
| me (stage 1's best) | 119 (0.50) | 183 (0.68) | 246 | 107 (1.00) | 26 (1.52) | 265 (1.62) | 152 (1.56) | 40 (1.62) | 430 (1.41) | 852 (0.96) | 34.5 / 46.8 | 772 |
| me-y0a25 | | | | | | | | 41 (1.67) | 440 (1.45) | 948 (1.07) | 34.8 / 46.9 | 664 |
| **A** | 145 (0.62) | 313 (1.17) | 317 | 40 (0.37) | 7 (0.42) | 179 (1.09) | 97 (1.00) | 29 (1.18) | 342 (1.12) | **781 (0.88)** | **25.0 / 35.1** | 652 |
| **B** | 111 (0.47) | 150 (0.56) | 181 | 40 (0.37) | 7 (0.38) | 170 (1.04) | 101 (1.04) | 25 (1.01) | 334 (1.10) | **579 (0.65)** | **20.2 / 28.9** | 712 |
| **C** (stage 3, section 19) | 112 (0.48) | 203 (0.76) | 183 | 40 (0.38) | 11 (0.63) | 167 (1.02) | 84 (0.87) | 24 (0.97) | 330 (1.09) | **617 (0.69)** | **21.0 / 28.9** | 704 |

(C = the six other features + `mark-stack-512`: B's per-collection cost
with a 2 KB mark stack instead of 4 KB; its runs are stage 3's, where A
and B measured 751 / 667 Mcyc over the six trusted workloads (dl60's
number of compactions varies by run): section 19.)

(`*`: the C++ collector runs out of memory on dl90 in every run; the
proved configurations complete it.)

Against the C++ collector, configuration B (A in parentheses):
- **Total GC cycles**: 0.65x (0.88x) over the six trusted workloads; per
  workload 0.37-1.10x (0.37-1.18x); the sandboxed gcload heaps 1.01x /
  1.10x (1.18x / 1.12x), against 1.62x / 1.41x without the features.
- **Minor collection**: per collection (policy young space, 2-6 young
  pages) 59 kcyc (steady40), 135 (alloc30), 205 (dl60); per young page 11,
  25, 48 kcyc against the C++ one-page scavenge's 29, 64, 86 (0.4-0.56x).
  A one-page minor collection without features was 1.9-2.1x a scavenge
  (section 12); `mark-scan` takes 20-30 % off it.
- **Longest collection**: 28.9 ms against 20.7 (1.40x) overall; per
  workload 0.92-1.50x (dl30 1.39, dl60 1.27, dl90 1.40, steady40 0.92,
  alloc20x3 1.31, service20x2 1.31, gc-strings 0.95, gc-worker 1.50) and
  alloc30 2.5x (a 6.3 ms compaction against a 2.5 ms collection). A: 35.1
  ms (1.70x). Stage 1's `me`: 46.8 ms (2.26x).
- **Peak heap**: sum of the workloads' peaks 712 KB against 444 (1.60x;
  A 1.47x); the least free system memory at a collection 20.6-28.4 KB
  against 17.8-26.4 (no worse), and dl90 fits.
- **RAM per heap**: the collector's tables 5.0-6.0 KB per heap (alloc20x3,
  four heaps: 15.3 KB; the gcload worker 2.2 KB), as in stage 1; the
  features add none. The C++ collector needs the VM's 4 KB spare chunk
  instead. B also needs 3.5 KB more stack per scheduler thread: the least
  free stack of the C6's scheduler thread (8 KB) was 4,144 B with A and
  640 B with B (`GCDEV stack_free`), so B on a product needs the scheduler
  threads' stacks grown by 4 KB each (classic ESP32: two threads, 8 KB of
  RAM; `Scheduler::start_thread`), a C++ change outside this branch.
- **Firmware** (classic ESP32, `xn-` builds, no statistics): A 1,493,008 B
  toit.bin, B 1,493,776 B against the default build's 1,464,160 (+28.8 /
  +29.6 KB; flash text+rodata +28.6 / +29.3 KB; static DRAM +744 B; no
  IRAM change); +1.5 / +2.3 KB over `me-y0a25` without features. All fit
  the 0x1a0000 app partition (13 % free).
- **End-to-end** (wall time, median and min-max of 3): six trusted
  workloads 45.70 s (B) and 47.66 s (A) against 46.65 s (-2 % / +2 %); per
  workload B: dl30 7.47 (7.43-7.47) against 8.09, dl60 7.73 (7.69-8.59)
  against 8.35, alloc30 8.35 (8.27-8.40) against 8.72, steady40 3.46
  (3.46-3.53) against 3.44, alloc20x3 13.73 (13.69-13.77) against 13.39,
  service20x2 4.96 (4.67-5.75) against 4.66, gc-strings 5.57 against
  5.07, gc-worker 4.49 against 4.37.
- The quota prototype on B (`me-y0a25+all7@q`, 3 runs): gc-worker 334 -> 360 Mcyc, gc-strings 25 -> 27: no gain, as in section 15.

**What remains above the C++ collector, and why.**
1. *The longest pause* (1.3-1.5x on the large live sets): it is a full
   compaction at the heap's limit, and a proved compaction costs
   1.25-1.5x a C++ mark-compact at the same used size even with every
   feature (16-32 KB: 1,409 against 1,134 kcyc; 80-96 KB: 4,244 against 3,136; trace 1.2x, places + update + slide 2.0x).
   The policy compacts at the limit by the reviewed rule ("bounds and
   quota compact"); a sweep at the same size costs half of that (96 KB: 2,175 kcyc, 1.24x the C++ mark-sweep).
2. *Small multi-process and sandboxed heaps* (alloc20x3, service20x2,
   gcload: 1.0-1.1x): every heap pays the full collections' fixed part
   and its tables; the gcload heaps run only full collections (section
   15).
3. *Memory*: 1.5-1.6x the peak heap (whole-page promotion, aging only
   partly undoes it) and 5-6 KB of tables per heap.

**The next proof-side item for devices.** A mark stack of 256 entries
(`MSTACK` is a `cfg` constant; `lemma_mask` is the only proof that names
its size, by `bit_vector`): about B's trace speed (the rescans begin
above 64 entries; measure where they stop) for 1 KB of stack instead of
4 KB, so no scheduler-thread stack has to grow. Estimate: half a day
(the proof change is one lemma; Verus runs take 45 s), plus a device run.
After it: a pause bound for the compaction at the limit, either by
letting the policy sweep or evacuate there (a review of the quota and
refusal rules with their model-checker jobs, not a new proof: about a
week) or by an incremental mark (a new proof with a write-barrier
obligation: months).

## 17. Checks (stage 2)

- Default device build unchanged: `scripts/cmp-loaded.sh f2base f2`
  (classic ESP32, base db5eca318 against c914e7dda with this file
  modified): 16 loaded sections identical, `.flash.appdesc` differs in the
  version string only (the first build of the stage, at db40d699e, had all
  17 identical). The default device staticlib
  (`device-runtime,checked-loop,sandbox-gc`, xtensa-esp32 and thumbv7m):
  identical after normalization (`gc-generational/cmpcode.sh`,
  `logs/cmpcode.log`).
- The host build's preprocessed text of `src/sandbox_gc.cc`, `src/heap.cc`
  and `src/third_party/dartino/two_space_heap.cc` is the base's
  (`scripts/host-pp.sh`): every addition is under `TOIT_GC_DEVICE_STATS`
  or `TOIT_SANDBOX_RUST_GC_EXPERIMENT`.
- `verified/check.sh --only no-python,epoch,epoch-self-test,contracts,layout-device`:
  passed (`logs/check-sections.log`).
- Verus with the device feature subsets: section 13 (949 verified, 0
  errors; `logs/verus32-all6.log`, `logs/verus-msfspd.log`).
- Device runs: 60 measured boots on the C6 (and one validation boot; the gendrv list each), every one to the
  end: no panic, reset, `Guru Meditation`, FATAL or verifier failure
  (`logs/run-r*.txt`, `faults` column). The measurement-only patch was
  never committed (no `crate::tick(` call in `git diff db5eca318` of `verified/gc/src`: that directory is unchanged).
- What changed in the repository (all default off): `src/heap.h`,
  `src/heap.cc`, `src/third_party/dartino/two_space_heap.h` (statistics),
  `src/sandbox_gc.cc` (17 tick blocks and the minor collection's counts
  under `TOIT_GC_DEVICE_STATS`; the two cuts and the quota prototype under
  `TOIT_SANDBOX_RUST_GC_EXPERIMENT`: `rust_gen_quota_minor`,
  `rust_gen_cuts`, `rust_gen_old_tables`, `TwoSpaceHeap::rust_gen_clear_cards`,
  `TwoSpaceHeap::collect`), the Kconfig string and its CMake plumbing
  (`toolchains/idf/components/toit/Kconfig`, `CMakeLists.txt`,
  `verified/CMakeLists.txt`), this file. Extracted functions whose
  experiment-only text changed: `rust_gen_old_tables`
  (`gen-glue-old-tables`), `TwoSpaceHeap::rust_gen_clear_cards` (the
  card-clearing jobs), `TwoSpaceHeap::collect` (`heap-quota-rust`); the
  harnesses parse the host configuration, where the text is unchanged
  (not re-run).

## 18. Classic ESP32, and what remains

- **Classic ESP32** (*run in stage 4, sections 20-25*): built, not run (the rig boards were absent at every
  check). Firmware for the rig: `x-me-y0a25+all7` and `x-gen` (statistics,
  no phase patch; `TARGET=esp32 scripts/fw-gen.sh`), sizes in section 16;
  to run: `scripts/run-gen.sh b1 esp32 x-gen x-me-y0a25+all7` (driver
  without ballast, `progs/gendrv/gendrv.toit`), and the same on b2. The
  Xtensa build compiles `trailing_zeros` without `nsau` (section 13): the
  classic ESP32's `mark-scan` gain should resemble the C6's.
- **Not done**: a mark stack between 64 and 1,024 entries (a proof
  change: section 16's next item); the C++ change that grows the
  scheduler threads' stacks for `large-mark-stack`; the word-wise card
  test with aligned loads (section 14: as written, slower); soaks and the
  perfbench set with the features; a count of mark-stack overflows (the
  40 % rescan share is inferred).
- **Recommended device configuration, under the texts in force since
  2026-12-19**: stage 1's (`rust-minor-evacuate-all`, aging 25 %, tails as
  waste, policy young space, slot room 256) plus `mark-scan`,
  `fused-slide`, `page-bounds` (A, verified as a subset), and
  `large-mark-stack` once the scheduler threads' stacks are 4 KB larger or
  a 256-entry stack is proved (B). *Stage 3 (section 19): 256 entries do
  not help; a 512-entry stack is proved and measured (C).*

# Stage 3: the mark stack's size (branch `gc/mark-stack-256`)

Branch `gc/mark-stack-256` from `gc/gen-device-pause` (144a89b6b), a SIDE
branch. Durable copy, scripts and logs:
`opentoit-sandbox-artifacts/gc-gen-device/mark-stack/` (`README.md`
there). Board: the ESP32-C6 again, the earlier procedure (`guard.sh`
before every flash, full erase, no WiFi, no dump); the classic-ESP32 and
S3 rig boards were absent (`/dev/ttyEsp32*` missing).

## 19. How deep the trace goes, and a 512-entry mark stack [measured, proved]

**Counting.** A MEASUREMENT-ONLY patch (`scripts/mkpatch-ms.sh`, never
committed): three counters in `verified/gc/src` (the stack's high-water
mark after a push in `mark_val`, the refused pushes, the passes of
`drain_all`'s rescan loop), taken after every collection by
`ObjectHeap::gc` and printed per heap and kind (`GCMS`), with the least
free stack of each scheduler thread (`GCMSSTACK`,
`uxTaskGetStackHighWaterMark` of the tasks `Thread::spawn` made). Up to a
stack's first refused push the trace pushes the same entries whatever
the size, so with an unbounded stack a collection overflows a stack of S
entries exactly when its high-water mark exceeds S.

*Host first* (32-bit, 4 kB pages, the stack forced to 16,384 entries,
`me-y0a25`, one run; `logs/host32-depth-ub*.txt`): largest high-water mark
of the full / minor collections and the full collections above 64 / 128 /
256 / 512 entries: dl30 305 / 181, 71 / 70 / 70 / 0 of 72; dl60 508 / 256,
33 / 32 / 32 / 0 of 34; dl90 508 / 305, 15 / 14 / 13 / 0 of 16 (4 of 90
minor collections above 256); steady40 223 (2 / 1 / 0 of 3); alloc30 100;
alloc20x3 65-74; service20x2 95-96; gc-strings 105 (120 of 195 above 64);
gc-worker 32. The deep stacks are Toit's arraylets: a `List` of more
than 500 elements is backed by 500-element arrays, and scanning one
pushes every fresh element (dl30-dl90 hold 256, 512, 768 records); 512
is the first power of two above an arraylet and its path.

*On the C6* (3 runs each; `scripts/msum.sh`, `logs/msum.md`): with 1,024
entries (B) the largest marks are 305 / 511 / 508 (dl30 / dl60 / dl90,
full) and 234-255 (minor); collections above 64 / 128 / 256 / 512, summed
over 3 runs: dl30 459 / 246 / 207 / 0, dl60 595 / 235 / 212 / 0, dl90 352
/ 162 / 147 / 0. With 64 entries (A) each of them rescans exactly once
(rescans dl30 459, dl60 595, dl90 352; refused pushes 53,907 / 107,726 /
105,831; alloc30 4, steady40 4, alloc20x3 27, service20x2 66, gc-strings
360, gc-worker 0). With 256 entries (`xu-`: the size forced by the
patch, NOT proved, measurement only): every dl full collection still
rescans once (207 / 164 / 140), and the trace is no faster than A's
(dl90 compaction 5,604 kcyc against A's 5,146; longest 38.9 ms). With 512
(C): no refused push and no rescan in any workload; the largest mark is
511 (dl60), one entry short of the limit.

So 256 is not worth a proof; **512 is the size**: B's trace for half B's
stack.

**What it costs.** The mark stack is `[usize; MSTACK]` in the trace's
frame (`itrace::trace_ip`; `mark::mark` has its own, never at the same
time): 4 bytes per entry on the devices, 8 on LP64 hosts. 64 / 128 / 256 /
512 / 1,024 entries: 256 B / 512 B / 1 KB / 2 KB / 4 KB. `trace_ip`'s frame:
C6 under 400 B (A), 2,176 B (C), 4,224 B (B); classic ESP32 (`entry`)
432 / 2,224 / 4,272 B. Collections run on the thread that asks for them:
the scheduler threads (one per core, `OS::num_cores()`; 8 KB each,
`Scheduler::start_thread`, raised from 4 KB for SD-card mounting; the C6
has one, the classic ESP32 two). Least free stack of the C6's scheduler
thread (minimum of 3 runs): A 4,160 B, 256 entries 3,744 B, **C 2,688 B**
(2,800 in two runs), B 736 B. Classic ESP32: not measured (no board);
its frame grows by the same 1.8 KB.

**Proved** (commit 4a5455593): crate feature `mark-stack-512`
(`verified/gc/Cargo.toml`; `MSTACK` 512, `lemma_mask` by `bit_vector`
for 512; with `large-mark-stack` as well `MSTACK` is defined twice and
the crate does not compile); the experimental Kconfig string accepts it.
`verified/gc/check.sh` now verifies a third configuration, the
experimental device features (`DEVICE_FEATURES`: the hosts' seven with
`mark-stack-512` for `large-mark-stack`), at both widths: 949 verified,
0 errors (64 and 32 bits; default 942, hosts 949); `verified/check.sh`'s
rlimit-margin reads its JSON (`gc-dev-64`, `gc-dev-32`: largest
`fin::fin_node` 39.8 %, as in the default configuration).
`verified/check.sh --only verus,verus32,verus-cargo,verus-gc,rlimit-margin,audit`:
passed (`logs/check-sections.log`); no new section, so `verified/gate.sh`
is unchanged. No assume, admit, external_body or trusted text added (a
`compile_error!` for the exclusion was an unlisted plain-Rust item for the
audit, so the double definition does the job instead); no rlimit
changed. Stress: section 19's last paragraph.

**A, B, C on the C6** (`me-y0a25`, the evacuating combined mode with aging
25 % and tails as waste; A = mark-scan + fused-slide + page-bounds, B =
all seven with the 1,024-entry stack, C = the six others +
`mark-stack-512`; all three with the counters, 3 runs each, the C++
collector's runs of section 16 as the reference; `logs/summary-abc.md`,
`logs/featcmp-abc.md`):

| config | 6 trusted GC Mcyc (x C++) | gc-strings / gc-worker | dl90 compaction kcyc (trace) | dl30 evacuation | dl60 minor | longest ms (6 / all) | least free stack | peaks KB | wall s (6) | toit.bin (classic ESP32, `xn-`) |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| C++ (`gen`) | 889 | 25 / 304 | | | | 15.9 / 20.7 | | 444 | 46.65 | 1,464,160 (default build) |
| A | 751 (0.84) | 29 / 334 | 5,146 (2,698) | 1,800 | 223 | 25.1 / 35.0 | 4,160 | 664 | 47.66 | 1,493,008 |
| B | 667 (0.75) | 24 / 356 | 4,234 (1,552) | 1,383 | 197 | 21.0 / 28.8 | 736 | 664 | 46.52 | 1,493,776 |
| **C** | **617 (0.69)** | 24 / 330 | **4,253 (1,554)** | 1,382 | 201 | **21.0 / 28.9** | **2,688** | 704 | 45.93 | 1,493,776 |
| 256 (`xu-`, unproved) | 665 (0.75) | 24 / 354 | 5,604 (2,905) | 1,909 | 206 | 27.9 / 38.9 | 3,744 | 700 | 46.72 | |

C is B per collection (compaction, evacuation, trace within 0.5 %; the
longest collection 28.9 against 28.8 ms). The totals of dl60 and dl90
depend on how many compactions a run makes, which varies by run (B's dl60:
26 compactions in section 16, 72 here; the medians of 3 above): compare
the per-collection columns. C against A: full collections -17 to -23 %
(dl90 compaction 5,146 -> 4,253 kcyc, its trace -42 %; dl30 evacuation
-23 %), the longest collection 35.0 -> 28.9 ms (-17 %), the six trusted
workloads 751 -> 617 Mcyc (0.82x; 0.84x -> 0.69x the C++ collector),
gcload 1.17 / 1.10x -> 0.97 / 1.09x the C++; minor collections equal
within noise; firmware +768 B; 1,472 B less free stack.

**Is C shippable, from the stack's point of view?** There is no written
margin rule: the repository has none, ESP-IDF's RAM guide says to size a
stack from its high-water mark and "allow some safety margin", and the
builds detect an overflow only by the FreeRTOS canary at a context switch
(`CONFIG_FREERTOS_CHECK_STACKOVERFLOW_CANARY`, no end-of-stack
watchpoint), i.e. after memory next to the stack was overwritten. On the
scheduler thread C leaves 2.7 KB of 8 (33 %) on these workloads, against
B's 0.7 KB (9 %): by that measure C is shippable and B is not. **But a
collection does not run only there** [read in the code, not measured]:
`Scheduler::gc` collects the idle processes on the calling thread
(`scan_gc_targets`), and it is called (a) from mbedTLS's allocation hook
(`src/resources/tls.cc`, `tagging_mbedtls_calloc`: when a `calloc` fails
inside a handshake, i.e. nested under mbedTLS's frames of 1.1-1.4 KB
each), (b) from BLE callbacks on the NimBLE host task
(`src/resources/ble_esp32.cc`, `BleCallbackScope::gc`;
`CONFIG_BT_NIMBLE_HOST_TASK_STACK_SIZE=4096`), (c) from `toit_gc()`
(`src/messaging.cc`, external C code). C adds 1.8 KB to each of those
paths; on a 4 KB NimBLE task a 2.2 KB trace frame alone is half the stack.
So C needs, before it ships: the least free stack measured on those paths
(a handshake with the calloc hook firing; a BLE callback collecting), or
those callers changed to have a scheduler thread collect (a C++ change
outside this branch). The same question stands, smaller, for A and for the
default device collector (64 entries), whose collection on the NimBLE task
has not been measured either.

**Stress** (`scripts/bench_crate.sh`, a copy of
`gc-generational/bench_crate.sh` with `FEATURES`: the device
configuration, 2 widths x 3 crate names x 4 seeds; `logs/bench-crate-dev.log`):
24 runs, 618 functions each, none failed; widest `fin::fin_node`
11.6-39.8 % of its limit, then `places::do_obj` 33.9 %, `weak::weak_live`
33.8 %; every function under 40 % in every run.

**Default build unchanged.** The default device staticlib
(`device-runtime,checked-loop,sandbox-gc`, xtensa-esp32 and thumbv7m)
is identical after normalization to 5447d5a63's
(`gc-generational/cmpcode.sh`, `logs/cmpcode.log`); the default
classic-ESP32 firmware (`f2`) against the base 144a89b6b's
(`scripts/cmp-loaded.sh f2base f2`, `logs/cmp-loaded.log`): 16 loaded
sections identical, `.flash.appdesc` differs in the version string only
(`v2.0.0-1473-g144a89b6b` / `v2.0.0-1475-gc708d6757`; both checks
rerun at c708d6757).

**Classic ESP32** (*run in stage 4, sections 20-25*): built (`xn-me-y0a25+all6.m512` for the size,
`x-me-y0a25+all6.m512` with statistics for the rig), not run. To run:
`scripts/run-gen.sh b1 esp32 x-gen x-me-y0a25+all6.m512` (and b2), and
`mkpatch-ms.sh`'s counters (an `xm-` build) for the two scheduler
threads' least free stack.

**Recommended device configuration, under the texts in force since
2026-12-19**: section 18's, with C's features (`mark-scan fused-slide
page-guess page-shift page-bracket page-bounds mark-stack-512`) once the
collections outside the scheduler threads are measured or moved (above);
A until then. Not measured: A + `mark-stack-512` without the three
lookup features that are slower alone (section 13); it would need its own
Verus configuration.

# Stage 4: the classic ESP32 (branch `gc/esp32-classic`)

Branch `gc/esp32-classic` from `gc/stack-depth` (28e39b36b), a SIDE,
MEASUREMENT branch: no source change; this file and STACK-DEPTH.md only.
Durable copy, scripts, programs and logs:
`opentoit-sandbox-artifacts/gc-gen-device/classic/` (`README.md` there).
All numbers in this stage are from a **classic ESP32** (the product
target: Xtensa LX6, dual core, 240 MHz, no SPIRAM, its real memory, NO
ballast); the earlier stages' numbers are the C6's.

## 20. Classic ESP32: boards and method [done]

**Boards** (read-only esptool `flash-id` of every serial device, under the
board-sharing protocol; `logs/inventory.md`): two classic ESP32
(CP2102N `...e682e471...`: ESP32-D0WD-V3 rev v3.0, 4 MB flash, MAC
c4:dd:57:5b:f6:20, "e1", used for every run below; CP2102N `...10cbfb2c...`:
ESP32-D0WD rev v1.0, 4 MB, MAC 98:cd:ac:61:6e:cc, "e2", the other agent's
LAN-test board (paired with e1 there) for most of the session, used at
the end for a confirmation, section 21), two ESP32-C6 (the earlier
stages' `...5959032636`, and an Espressif USB-JTAG board MAC
40:4c:ca:ff:fe:41:31:20; not used), an ESP32-H2 (not permitted), a CH340
where no ESP answered (not used), the FTDI JTAG probe (not touched). No
ESP32-S3 or C3 is connected, so the optional third-chip sanity run was not
possible. `scripts/guard.sh` allows exactly the two classic boards and the
two C6 by by-id path and checks chip type and MAC before every flash.

**Method**: as on the C6 (section 2; same Kconfig strings, `fw-gen.sh`
`x-` builds with statistics, same programs) with these differences:
- the driver is `progs/gendrv/gendrv.toit` (no ballast): the workloads get
  whatever the configuration leaves free;
- the firmware with the driver's container is 1.76 MB and does not fit the
  default 0x1a0000 app partition: every flash uses `progs/partitions-test.csv`
  (one 0x2c0000 app partition; full erase before the first run of each
  firmware);
- milliseconds are at 240 MHz (1 kcyc = 4.17 us); GCDEV times a collection
  in CPU cycles on its core (a collection that changed cores by the us
  clock, as on the C6);
- configurations: `gen` (the C++ collector), `comp` (`rust-inplace-all`),
  `me` = `me-y0a25` (the evacuating combined mode with aging 25 % and tails
  as waste, no features), A = `me-y0a25+ms.fs.pd`, C =
  `me-y0a25+all6.m512`; 3 boots each (`logs/e1-x-*-gendrv-r[123].txt`).

Every one of the 15 gendrv boots ran the list to the end: no panic, reset,
`Guru Meditation`, FATAL or verifier failure. Run-to-run spread: GC cycles
under 3 % for the single-process workloads (as on the C6), wall times
within 0-2 % for one firmware, except where a run made a different number
of compactions (given as min-max below).

## 21. Classic ESP32: the gendrv workloads (3 runs each) [measured]

GC Mcyc per workload (median of 3; x the C++ collector), `logs/summary-e1.md`
(`*`: out of memory in every run, exit 1):

| config | dl30 | dl60 | dl90 | alloc30 | steady40 | alloc20x3 | service20x2 | gc-strings | gc-worker | 6 trusted | longest ms (6 / all) | sum of peaks KB | wall s (6) |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| gen (C++) | 312 | 390 | 131* | 180 | 28 | 375 | 183 | 41 | 428 | 1,469 | 11.6 / 16.4 | 428 | 49.62 |
| comp | 1,436 (4.60) | 1,389 (3.56) | 947 | 691 (3.84) | 324 (11.4) | 1,628 (4.34) | 1,127 (6.15) | 63 (1.52) | 580 (1.36) | **6,595 (4.49)** | 25.0 / 35.3 | 452 | 69.59 |
| me | 451 (1.45) | 533 (1.37) | 337* | 261 (1.45) | 201 (7.08) | 564 (1.50) | 697 (3.80) | 70 (1.69) | 615 (1.44) | **2,707 (1.84)** | 25.5 / 33.9 | 536 | 58.41 |
| A | 408 (1.31) | 476 (1.22) | 299* | 241 (1.34) | 186 (6.55) | 612 (1.63) | 680 (3.71) | 60 (1.44) | 599 (1.40) | **2,602 (1.77)** | 22.4 / 30.4 | 512 | 58.54 |
| C | 330 (1.06) | 400 (1.03) | 264* | 245 (1.36) | 149 (5.26) | 516 (1.38) | 649 (3.54) | 53 (1.27) | 614 (1.44) | **2,290 (1.56)** | 19.2 / 25.8 | 524 | 53.81 |

Collections by kind (median of 3; gen: scavenge / mark-sweep /
mark-compact; the others: minor / compaction / sweep / evacuation),
`logs/table-e1.md`:

| workload | gen | comp | me | A | C |
|---|---|---|---|---|---|
| dl30 | 1665/3/81 | 553 | 362/106/2/4 | 362/106/2/4 | 332/93/2/13 |
| dl60 | 1634/3/82 | 283 | 202/85/2/0 | 200/85/2/0 | 206/82/2/0 |
| alloc30 | 1684/2/0 | 377 | 836/0/2/0 | 836/0/2/0 | 836/0/2/0 |
| steady40 | 569/3/1 | 228 | 215/107/2/0 | 215/107/2/0 | 180/91/2/0 |
| alloc20x3 | 2540/5/4 | 1212 | 1246/49/4/1 | 1245/106/4/0 | 1248/41/5/0 |
| service20x2 | 672/2/17 | 1102 | 233/544/157/0 | 226/516/157/1 | 234/551/138/0 |
| gc-strings | 593/0/8 | 197 | 2/196/1/0 | 1/195/1/0 | 1/195/1/0 |
| gc-worker | 324/599/895 | 1387 | 2/1385/1/0 | 2/1385/1/0 | 2/1385/1/0 |

Longest collection ms / peak heap KB / least free system memory at a
collection KB / wall s median (min-max), `logs/longest-peak-free-wall-e1.txt`:

| workload | gen | comp | me | A | C |
|---|---|---|---|---|---|
| dl30 | 7.5 / 96 / 4.2 / 8.02 (8.02-8.02) | 15.5 / 80 / 4.9 / 13.04 | 16.0 / 96 / 4.9 / 8.81 (8.47-8.81) | 13.7 / 96 / 4.9 / 8.77 (8.47-8.77) | 11.5 / 88 / 4.9 / 8.28 (8.28-8.45) |
| dl60 | 11.6 / 96 / 6.9 / 8.40 | 25.0 / 108 / 7.3 / 12.55 | 25.5 / 100 / 7.2 / 9.04 (8.85-9.23) | 22.4 / 100 / 7.2 / 8.92 (8.74-9.09) | 19.2 / 100 / 7.2 / 8.52 (8.41-8.78) |
| dl90 | 16.4* | 35.3 / 120 / 3.2 / 8.57 | 33.9* | 30.4* | 25.8* |
| alloc30 | 2.0 / 28 / 74.9 / 12.54 | 7.9 / 36 / 64.2 / 14.72 | 6.2 / 40 / 32.0 / 13.44 | 5.2 / 40 / 32.1 / 13.45 | 4.9 / 40 / 32.0 / 12.53 |
| steady40 | 3.7 / 44 / 50.6 / 3.26 | 6.3 / 48 / 39.8 / 4.52 | 7.3 / 80 / 7.5 / 5.09 (4.57-5.10) | 6.2 / 52 / 7.5 / 5.04 (5.01-5.31) | 5.9 / 80 / 7.5 / 3.92 (3.56-4.30) |
| alloc20x3 | 2.7 / 76 / 30.1 / 12.68 | 6.4 / 100 / 1.7 / 15.45 | 7.0 / 108 / 5.1 / 13.89 (13.79-15.95) | 6.3 / 112 / 5.1 / 14.18 (14.01-14.43) | 5.9 / 108 / 3.3 / 12.76 (12.68-12.86) |
| service20x2 | 6.6 / 88 / 4.8 / 4.72 | 11.4 / 80 / 28.5 / 9.31 (9.13-9.79) | 12.2 / 112 / 4.3 / 8.14 | 11.7 / 112 / 3.7 / 8.18 (7.99-8.85) | 10.1 / 108 / 3.9 / 7.80 (7.75-8.31) |
| gc-strings | 2.1 / 28 / 80.1 / 5.23 | 2.1 / 32 / 59.9 / 5.43 | 2.8 / 40 / 31.0 / 5.52 | 2.0 / 40 / 31.6 / 5.46 | 2.1 / 40 / 35.1 / 5.09 |
| gc-worker | 1.9 / 24 / 82.9 / 5.00 | 2.8 / 32 / 53.6 / 5.28 | 3.3 / 40 / 29.1 / 5.65 | 2.9 / 40 / 33.1 / 5.68 | 2.9 / 40 / 33.1 / 5.67 |

**What differs from the C6, and why** [measured]:
- **The workloads start with less memory under the proved collector.**
  Free / largest block at the driver's start: gen 106.5 / 86 KB (all 3
  runs), comp 88-96 / 78 KB, me, A and C 71-75 / 53-57 KB; before
  steady40: gen 100 / 70 KB, C 74-77 / 29-33 KB. A heap report at an
  out-of-memory (soak, section 22) shows the system process's heap at
  8 pages (32 KB) under the proved collector. On the C6 the ballast hid
  this: it took memory until 128 KB were free, whatever the other heaps
  held (and its allocations collected them), so every configuration
  started equal. Section 23 separates the two effects.
- **So the generational modes run at the heap limit**: GCGEN2 `full_why`
  (`scripts/gen2sum.sh`): me dl30 280 of 325 full collections at the
  limit; steady40 213 of 253 (A: 371 of 380) are *fallbacks* (a minor
  collection that could not get its to-space page collects fully);
  service20x2 1,868 of 2,112 at the limit. Aging works where there is
  room (alloc30: 2,499 of 2,508 minors aged; alloc20x3: 3,072 of 3,861)
  and not in steady40 (0 aged). The least free memory at a collection is
  3-8 KB in dl30/dl60/steady40/alloc20x3/service20x2 with every proved mode.
- **dl90 runs out of memory with me, A and C** in every run (on the C6 they
  completed it); comp completes it (8.57 s), the C++ collector does not.
- Clock: the classic ESP32 needs more cycles per collection than the C6
  for the same workload (gen dl30 312 against the C6's 235-239 Mcyc;
  alloc20x3 375 against 150-163), for every collector.

**Confirmation on the second classic ESP32** (e2, ESP32-D0WD rev v1.0, MAC
98:cd:ac:61:6e:cc; free for a while after the other agent's test, taken
under the lease; gen and C, 3 runs each; `logs/summary-e2.md`,
`logs/table-e2.md`): the same start memory to the byte (gen
106,528-106,640, C 70,936-75,192), gen 1,471 Mcyc over the six trusted
workloads (e1: 1,469), C 2,253 (1.53x; e1: 2,290, 1.56x), longest
collection C 25.6 ms against 16.0 (1.60x; e1: 1.57x). Per workload as on
e1 except steady40 (C 75 Mcyc, 2.6x, against e1's 149, 5.3x: the number
of compactions at the limit varies by run).

Reading:
- **Compacting alone: 3.6-11.4x the C++ collector's GC cycles (4.49x
  summed), wall +17 % to +97 % on the trusted workloads, longest
  collection 2.2x.** As on the C6
  (3.1-11x, 4.2x): holds.
- **Evacuating combined mode: not at parity.** me 1.84x, A 1.77x, C 1.56x
  summed over the six trusted workloads (C6: me-y0a25 1.07x, A 0.84-0.88x,
  C 0.69x); per workload C 1.03-5.26x, the worst steady40 and service20x2
  (compactions at the limit and fallbacks, above). Only dl30/dl60 with C
  are near parity (1.06 / 1.03x). The sandboxed gcload heaps: 1.27-1.69x
  (C6: 0.97-1.67x).
- **Longest collection**: C 25.8 ms against 16.4 (1.57x), A 30.4 (1.85x),
  me 33.9 (2.07x); on the workloads all complete, dl60: C 19.2 against
  11.6 (1.66x), A 22.4 (1.93x). C6: C 1.40x, A 1.70x. About the same
  ratios, A and me somewhat worse.
- **Peak heap**: sum of the six trusted workloads' peaks 1.20x (A), 1.22x
  (C), 1.25x (me), 1.06x (comp); C6: 1.47-1.60x. Lower here because the
  heaps cannot grow: the limit, not the policy, decides. The least free
  system memory at a collection is WORSE with the proved modes on the
  small workloads (alloc30 32 KB against 75, steady40 7.5 against 51,
  gcload 29-35 against 80-83; C6: no worse).
- **Wall time** (six trusted workloads): gen 49.6 s, C 53.8 (+8 %), A
  58.5 (+18 %), me 58.4 (+18 %), comp 69.6 (+40 %). The GC cycles explain
  most of it (C: +3.4 s of GC for +4.2 s of wall; A: +4.7 s for +8.9 s;
  comp: +21.4 s for +20.0 s). Per workload, wall differences below about
  5 % (alloc30 12.53-13.45 s, gc-strings 5.09-5.52 s) are within the
  layout noise of separate builds; steady40 and service20x2 (+20 % to
  +97 %) are not.
  *Corrected 2026-12-16 (stage 7, sections 37-38): `gen` is the C++
  collector in the experimental build, whose program images land at a
  slow offset modulo the 16 KB cache way; the DEFAULT firmware runs the six
  workloads in 43.8 s, 6-7 s faster than `gen`, for that reason only. The
  ratios above compare builds at similar offsets (all experimental); against
  the default firmware every proved configuration is slower than this
  paragraph says (section 38). The layout noise is up to 12 % of the total
  and 25 % of alloc30 / alloc20x3, not "about 5 %".*

## 22. Classic ESP32: perfbench and soaks [measured]

**Perfbench** (`progs/suite/perfbench.toit` with its provider, 3 runs per
configuration, no ballast; per benchmark the median of the per-run
medians, against gen, and in parentheses the spread of the per-run
medians; `logs/perf-e1.md`):

| bench | gen (us) | comp | me | A | C |
|---|---:|---:|---:|---:|---:|
| rpc-200 | 366,426 (0.8 %) | 0.98 | 1.07 | 1.05 | 0.96 |
| rpc-echo-50 | 105,162 (0.7 %) | 0.97 | 1.08 | 1.12 | 1.00 |
| yield-2k | 21,687 (1.4 %) | 1.00 | 1.01 | 1.02 | 1.02 |
| tasks-1k | 242,108 (0.3 %) | 1.00 | 1.00 | 1.00 | 1.00 |
| tison-2k | 68,006 (0.2 %) | 1.03 | 1.04 | 1.00 | 0.98 |
| json | 300,156 (1.0 %) | 0.89 | 0.93 | 0.93 | 1.00 |
| json-encode-30 | 95,880 (0.5 %) | 0.98 | 0.95 | 0.94 | 0.98 |
| json-decode-30 | 165,466 (0.4 %) | 0.88 | 1.03 | 0.99 | 1.14 |
| map-set | 112,739 (0.5 %) | 0.93 | 1.08 | 0.97 | 1.02 |
| map-int-1k | 52,964 (1.3 %) | 0.98 | 0.99 | 0.94 | 0.94 |
| set-str-1k | 32,952 (0.1 %) | 0.94 | 0.94 | 0.92 | 0.91 |
| interp-1k | 13,311 (1.5 %) | 0.99 | 0.95 | 0.94 | 0.95 |
| strings | 139,138 (0.3 %) | 1.01 | 0.99 | 0.97 | 1.04 |
| gc-n (perfbench + provider heaps) | 1,291 | 0.16 | 0.21 | 0.19 | 0.20 |
| gc-Mcyc | 149.7 | 0.72 | 0.77 | 0.64 | 0.62 |

The per-run medians of one firmware agree within 0-1.6 %. With the room
the perfbench container has (it is the only workload), every proved
configuration collects 5-6x less often than the C++ collector and spends
0.62-0.77x its GC cycles (C6: 0.10-0.11x the collections, 0.19-0.29x the
cycles). The benchmark times lie between 0.88x and 1.14x; the GC share of
these benchmarks is small (150 Mcyc = 0.6 s over the whole set), so
differences of this size between separate builds are the classic ESP32's
flash-cache layout noise (end-to-end times are bimodal between builds: a
code shift of a few bytes alone has moved tison-2k between 63 and 86 ms),
not the collector: no benchmark is clearly faster or
slower. The compacting collector is NOT 1.20-1.60x slower here (the
gc-all-device result of an earlier compacting collector): 0.88-1.03x.

**Soaks** (the gendrv list again and again for 15 minutes on one boot,
`progs/gendrv/gendrv-soak.toit`, no ballast; one soak per configuration;
the capture ends at 20 minutes; `logs/soak-e1.txt`):

| config | boots | rounds | workloads | failed (not dl90) | dl90 failed | crashes | system-process OOM restarts | GC Mcyc | longest ms | least free / largest block at a collection KB | free after a round KB (first, last) |
|---|---:|---:|---:|---|---:|---:|---:|---:|---:|---|---|
| gen | 1 | 15 + end | 144 | 4 (dl60) | 16 of 16 | 0 | 0 | 31,732 | 16.4 | 0.7 / 0.3 | 113 -> 84 |
| A | 2 | 11, restart, 6 | 160 | 8 (5 dl60, 2 alloc20x3, 1 garbled line) | 18 | 0 | **1 (after round 11)** | 71,592 | 29.7 | 1.5 / 0.5 | 90 -> 73 (first boot) |
| C | 2 | 12, restart, 6 | 166 | 11 (7 dl60, 4 alloc20x3) | 19 | 0 | **1 (after round 12)** | 67,369 | 25.7 | 2.5 / 0.6 | 94 -> 82 |

No panic, Guru Meditation or stack overflow in any soak. **But both
proved configurations restarted once**: "Out of memory in system process;
restarting to attempt to recover." (a deep-sleep reset; the heap report
just before it shows the system process's heap at 8 pages, 32 KB), after
about 13 minutes, when a dl60 workload had taken the memory. The free
memory after a round falls by about 2 KB per round with every collector
(gen 113 -> 84 KB; the C6 showed the same, not the collector's), so the
proved configurations, which start each round about 20 KB lower, reach
the system process's limit within the 15 minutes and the C++ collector
does not. On the C6 (ballast to 128 KB) no soak restarted. The C++
collector's dl60 failed in 4 of 16 rounds (C6: 8 of 17).

## 23. Classic ESP32: the same start memory for every collector [measured]

To separate the two effects of section 21 (less memory at the start, and
the collection itself), the C++ collector and the compacting one ran the
gendrv list with a ballast that brings the free memory at the driver's
start down to the proved generational modes' (`progs/gendrv/gendrv-eq.toit`:
71 KB target, 4 KB byte arrays held by the driver, as on the C6; 3 runs
each; `logs/e1-x-{gen,comp}-eq-r*.txt`, `logs/table-eq-e1.md`). Started at
72 KB free (largest block 61 KB; ballast 48-52 KB) the C++ collector runs
out of memory in **dl30 (2 of 3 runs), dl60 (3 of 3), alloc20x3 (3 of 3)
and service20x2 (1 of 3)**, besides dl90; the compacting collector (67-71
KB free) only in dl60 (1 of 3) and dl90. me, A and C, which start there
without a ballast, complete dl30, dl60, alloc20x3 and service20x2 in every
run (section 21). Where the C++ collector completes, its cost barely
changes (alloc30 192 Mcyc against 180, steady40 31 against 28, gc-worker
298 against 428): steady40 starts its workload with 39-43 KB free and a
20 KB largest block there (C: 74-77 / 29-33 KB) and still costs 31 Mcyc
against C's 149.

So on the classic ESP32:
- in the same memory the proved modes **fit** workloads the C++ collector
  does not (the C6's dl90 result, here at 30-60 KB live); the proved
  modes' configurations leave 31-35 KB less free at the driver's start
  (the system process's heap under the trusted growth policy, and garbage
  the C++ collector's allocations collect sooner: the gen driver held
  14 KB of it before the ballast's allocations collected it);
- the cost gap of steady40 and service20x2 is the collection, not the
  start memory: a minor collection needs a free 4 kB-aligned page for its
  to-space, and at a 2-8 KB largest free block it falls back to a full
  compaction (steady40: 213 (me) to 371 (A) fallbacks over the 3 runs, none
  aged), where the C++ scavenge copies into the VM's reserved spare chunk
  ("spare new-space"
  in the heap reports) and needs no new memory.

## 24. C6 against classic ESP32: does each conclusion hold? [measured]

| conclusion (C6, sections 9, 16, 19; STACK-DEPTH.md) | C6 (ballast to 128 KB free) | classic ESP32 (real memory) | holds on the classic ESP32? |
|---|---|---|---|
| compacting alone 3-11x the C++ GC cycles | 3.1-11x, 4.2x summed | 3.6-11.4x, 4.49x summed; wall +17 % to +97 % | **yes** |
| evacuating combined mode about at parity, better with features | me 0.99x, me-y0a25 1.07x, A 0.84-0.88x, C 0.69x | me-y0a25 1.84x, A 1.77x, C 1.56x; per workload C 1.03-5.26x (dl30/dl60 1.03-1.06x; steady40 5.3x, service20x2 3.5x) | **no** (section 21: full collections at the limit and minor-collection fallbacks in the classic ESP32's tight, fragmented memory) |
| longest collection 1.4-1.7x the C++'s | C 1.40x (28.9 / 20.7 ms), A 1.70x | C 1.57x (25.8 / 16.4 ms), A 1.85x, me 2.07x; dl60 alone C 1.66x, A 1.93x | **about** (0.15-0.2 higher) |
| peak heap about 1.5x, least free system memory no worse | peaks 1.47-1.60x; least free 15-30 KB against 17-25 | peaks 1.20-1.25x (the heaps cannot grow); start memory 71-75 KB against 106.5 KB; least free at a collection 7.5-35 KB against 51-83 KB on the small and sandboxed workloads | **peak: lower ratio; least free: no, worse** |
| proved modes fit live sets the C++ collector cannot | dl90 completes with comp, me, mea; the C++ collector fails | dl90 fails with gen, me, A, C (comp completes); at the same start memory (section 23) the C++ collector fails dl30, dl60, alloc20x3, service20x2, the proved modes complete them | **yes, at 30-60 KB live instead of 90** |
| perfbench (room): proved modes collect less | 0.10-0.11x the collections, 0.19-0.29x the GC cycles; times 0.74-1.07x | 0.16-0.21x the collections, 0.62-0.77x the GC cycles; times 0.88-1.14x (layout noise) | **yes, smaller gain** |
| soak: no crash, proved modes keep dl60 alive | no crash or restart; C++ dl60 out of memory in 8 of 17 rounds | no crash; C++ dl60 out of memory in 4 of 16 rounds; **A and C: one system-process out-of-memory restart each** after 11-12 rounds | **no**: a restart the C6 did not show |
| stack: scheduler threads | least free A 4,160-4,576, C 2,688-2,784 B of 8 KB | A 3,968-3,984, C 2,080-2,256 B | **yes**, 0.5-0.6 KB less |
| stack: BLE scan callback | A 1,888 B left, C 96 B left (no crash) | A 1,216 B left, **C overflows** (3 of 3 runs) | **C: worse than predicted on the C6, as the static ESP32 table said** |

## 25. Classic ESP32: the answer, failures, boards, checks

**Answer.** On the product target the picture of stages 1-3 changes
where memory matters. The compacting collector alone stays 3.6-11x the
C++ collector's GC cycles (as on the C6). The evacuating combined mode
does NOT reach the C++ collector here: 1.56x (C) to 1.84x (me) summed,
because in a classic ESP32's real, fragmented memory the generational
heaps run at their limit and the minor collection falls back to full
compactions when it cannot get a to-space page; the C6 with a ballast to
128 KB free did not show this, because the ballast both left more room
than the proved configurations leave on a classic ESP32 (71-75 KB at the
driver's start against the C++ collector's 106.5 KB) and collected the
other heaps. In the same memory, though, the C++ collector cannot run 30-60
KB live sets that the proved modes complete (section 23). Pauses are
1.6-2.1x the C++ collector's (C 1.6x, A 1.9x; C6: 1.4-1.7x). In 15-minute soaks both A
and C hit one system-process out-of-memory restart (C6: none), and C
overflows the NimBLE host task's 4 KB stack on the first BLE scan callback
that collects (STACK-DEPTH.md section 7). Not before a device default can
be recommended for the classic ESP32: (1) the system process's and the
trusted heaps' growth room under the proved collector (Kconfig
`TOIT_SANDBOX_RUST_GC_TRUSTED_*`: up to 32 KB of room per heap) sized for
a 100 KB device, (2) a minor collection that can run without a fresh page
(or a reserved to-space page, as the C++ collector's spare chunk), and (3)
the off-thread collections moved to a scheduler thread (for C) or the
BLE task's stack grown. A remains the configuration that fits the stacks.

**Failures.** None of my own runs crashed except where it measured an
overflow: the 3 BLE-task overflows of C (expected by the static table) and
the 2 system-process out-of-memory restarts in the soaks (a finding).
Out of memory (exit 1, by design) as in the tables. A first attempt at a
"squeeze" driver (allocate until failure, `gendrv-sq.toit`) killed the
driver at the failing allocation (no catchable exception) and was replaced
by the equal-start ballast (section 23). The default partition table
cannot hold the statistics firmware with the driver's container (1.76 MB
> 0x1a0000): the test layout was used. A coordination incident: my first
flash attempt on e1 (2026-12-16 08:54:01-08:54:23 UTC: chip check, full
erase in 17 s, the flash refused for the size) and its serial capture
(08:54:25-08:57:28) overlapped another agent's LAN test, which had started
using e1 as the peer of its leased board around 08:55 without a lease or a
line for e1; I stopped at 08:57 and resumed after its test ended (08:58),
holding the shared lease from then on.

**Boards left**: e1 (`...e682e471...`) erased at 10:51 UTC; e2
(`...10cbfb2c...`) erased at 11:00 UTC after its confirmation runs; the
two C6, the H2 and the CH340 device untouched by this stage (chip checks
only, read-only).

**Checks.** No source, proof, harness or trusted text changed on this
branch (this file and STACK-DEPTH.md only). Every flash went through
`guard.sh` (path allow-list, esptool chip type and MAC); the shared lease
was held for every board action after 08:59 UTC; no WiFi, no BLE
connection or pairing (passive scan only), no flash read or dump; the
artifacts hold no flash image or envelope.

# Stage 5: where the classic ESP32's memory goes (branch `gc/esp32-memory`)

Branch `gc/esp32-memory` from `gc/esp32-classic` (93d979d59), a SIDE,
MEASUREMENT branch. Everything trusted here stayed PROPOSED (in force since
2026-12-19); no proof, statement, assumption text or model-checker harness
changed, no trusted
text added. The source changes are EXPERIMENTAL only (all under
`TOIT_SANDBOX_RUST_GC_EXPERIMENT`, which only embedded builds define; the
default firmware is byte-identical, section 30). Durable copy, scripts,
programs and logs: `opentoit-sandbox-artifacts/gc-gen-device/memory/`
(`README.md` there). Boards: the two classic ESP32 (e1, e2), under the
shared lease, `guard.sh` before every flash; no WiFi, no BLE.

## 26. The 32-35 KB at the driver's start, byte by byte [measured]

**Method.** A MEASUREMENT-ONLY patch (`scripts/mem.patch`, never committed,
applied by `fw.sh` to its build copy: `mem-` builds): the glue's table
allocations (`rust_gc_reserve`, `rust_gen_reserve`, `rust_gen_old_reserve`,
the slot buffer) carry heap tag 5 ("gc tables" in the heap report); the
heap report also prints `MEMGLOBAL` (free, largest block, chunk bytes, the
VM spare chunk) and one `MEMHEAP` line per process heap (pages, used,
pages since the last collection, old pages and bytes, the four tables'
bytes, external memory, limit, the minor collections' fallbacks by reason)
and the `[rust-gc-tables]` counters. The driver (`progs/gendrv/gendrv.toit`)
prints a heap report at its start (right after the `GENDRV start` line),
before steady40, after every soak round and at its end. Same firmware
family as stage 4 (`x-` statistics builds; `gen` is the experimental
firmware with the C++ collector).

At the driver's start two process heaps exist: the system process (pid 0)
and the driver container (pid 1). C++ (`gen`): 106,504 B free; A
(`me-y0a25+ms.fs.pd`, stage 4's configuration): 70,608 B (heap report;
the `GENDRV` lines: 106,528-106,640 and 70,640, as in stage 4). me without
features: 70,608, to the byte. Difference 35,896 B:

| component | gen | A | A - gen (B) | per heap / global | when allocated | must it be that large? |
|---|---:|---:|---:|---|---|---|
| external byte arrays held by the system process (the gcload image's 4 KB chunks, received by RPC from the driver's `ContainerImageWriter`, dead) | 6,912 (2) | 31,488 (8) | **+24,576** | system process | at receipt; freed only by the system process's next collection | no: garbage. The system process's limit is its reserved bytes + the trusted room (`rust_gc_adjust_limit`: 50 % of the free memory above the growth mark, at most 32 KB), and a received message's blocks are charged without a check (`adopt_external_allocations`: only heaps with a quota check), so nothing collects it while it receives the image; the C++ collector's system process scavenges every 4 KB of new space and frees the young arrays |
| Toit heap pages, system process | 5 (1 new + 4 old; 15,568 used) | 6 (5 old with 15,400 used + 1 young; 15,960 used) | +4,096 | system process | page by page | no: old pages' tails (whole-page promotion) |
| Toit heap pages, driver | 3 (1 new + 2 old) | 5 (2 old + 3 young since its last collection; same 11 KB used) | +8,192 | driver | page by page | no: young garbage the room allows (pages since the last collection up to room/4 KB) |
| VM spare chunk | 4,096 | 0 | -4,096 | global | VM start | C++ only (`NO_SPARE_CHUNK`) |
| collector tables (tag 5) | 0 | 2,384 (6 blocks) | +2,384 | per heap: system 1,128 + 128, driver 912 + 128 | the full collection's tables when a page is added (`copying_allocate_slow`: "so that a collection allocates nothing"), grown only, kept; the old-page arrays (16 entries minimum) at the first collection | the full tables: 5 words per page + 2 per root + 6-8 per node + 64 words of slack, sized to the heap's pages when the page was added (not a maximum, but never shrunk); no minor table exists yet (no minor collection ran in either heap) |
| allocator headers, thread/other, event source, lwip, untagged | | | +368 | global | | allocation counts |
| static DRAM (`.dram0.bss`; `.data` equal) | 32,968 | 33,328 | +360 | global | link | the experiment's string buffer and the features' statics (the default firmware: section 5, +744 B with the experiment) |
| **free** | **106,504** | **70,608** | **-35,896** | | | |

Not in the difference: the GC metadata (mark bits, line words, the card
table: 16,384 B in both: GcMetadata's, allocated at start for every
build), thread stacks (thread/spawn 27,352 in both), the mark stack (in
the trace's frame on the collecting thread's stack, 256 B with 64
entries), the page pool (off: `TRUSTED_RETAIN_PAGES` 0, no page held), a
spare page (trusted heaps keep none: `TRUSTED_SPARE` n), the Rust entry
(allocates nothing: the tables are passed in).

**After the first round** (the `driver-end` report; the minor collections'
tables exist now): gen 113,520 free, A 85,920 (-27,600): system process 8
pages (3 old with 11.7 KB + 5 young since its last collection; used 28.5
KB) against 5 (+12 KB), driver 5 against 3 (+8 KB), tables 10,124 B (+10
KB: per heap the full tables 1.0-1.2 KB, the minor tables 2.8-2.9 KB, the
old-page arrays 128 B, the slot buffer 1,024 B), no spare chunk (-4 KB).
Before steady40: 81,328 against 100,264 (-19 KB). **The minor
collection's tables** (`collect_minor`: `5 nf + 4 no + nroots + rcap +
room + 6 nn + 2 (nn - ncb)` words, `rcap = nroots + room`, room 256
words): about 80 roots give 2.8 KB, of which 1 KB (the slot buffer's
`room` words) is unused when aging is on (the slot buffer is then the
heap's own 1 KB block): **pure waste**. They are sized to the collection
that needed them, grown only and kept between collections, so every heap
that ever ran a minor collection holds 4-5 KB of tables (full + minor +
slots + old arrays): in `alloc20x3` six heaps (system, driver, the parent
and three children) held about 21 KB at once (`MEMHEAP` at me's
out-of-memory report, run 1).

So the gap at the start is **garbage the trusted room lets idle heaps
keep** (29 KB: the system process's dead image chunks and young pages, the
driver's young pages), not tables (2.4 KB) or static memory (0.4 KB). It
is in the compacting build too (87.5 KB free at the start: 19 KB of
external arrays, 6 + 4 pages, 2.1 KB of tables).

## 27. The cuts [measured]

All under the experiment option, as knobs of the experiment's string
(hosts' variable names; `fw-gen.sh` knob letters in parentheses), on A:

- **T2, the slot buffer's words** (always on with the experiment, from
  26504f9a3): with aging the minor collection's tables leave out the `room`
  words of the slot buffer (`collect_minor`). -1,024 B per heap that ran a
  minor collection (driver-end tables 10,124 -> 8,188 B with two heaps); no
  cycle change (the words were never read).
- **y, the young space** (`TOIT_SANDBOX_GC_YOUNG_MIN_KB=8 YOUNG_DIV=2
  YOUNG_MAX_KB=32` plus the new `TOIT_SANDBOX_GC_YOUNG_EXT=1`): the young
  space is `clamp(old / 2, 8 KB, 32 KB)` (the hosts' policy function
  `rust_gen_young_pages`, with device values; before: 1 MB minimum, i.e.
  the young space was whatever the trusted room allowed, up to 32 KB) and
  the external memory taken since the last collection counts toward it, a
  page per 4 KB (`rust_gen_young_taken` in `copying_allocate_slow`; and,
  outside a retry, an external allocation or a received message's
  out-of-line blocks are refused while the young space is full, so the
  GC-and-retry protocol runs a minor collection first:
  `rust_gen_external_refused` from `Process::adopt_external_allocations`
  and `Process::should_allow_external_allocation`). The idle heaps then
  hold one or two young pages and no dead external arrays.
- **s, no room for the system process** (`TOIT_SANDBOX_GC_TRUSTED_ROOM_SYSTEM=0`,
  the existing Kconfig knob `TRUSTED_ROOM_SYSTEM`; the experiment's string
  may now set the trusted-heap knobs: `rust_gc_knob`): its limit is its
  doubled heap, as with the C++ collector.
- **t / T, the minor tables given back** (`TOIT_SANDBOX_GC_GEN_TABLES_FREE=1`:
  a collection that tries hard first frees the heap's minor tables and slot
  buffer; `=2`: every minor collection frees them when it is done, and the
  next one allocates them again: `rust_gen_drop_tables` in
  `TwoSpaceHeap::collect`). The full collection's tables stay (they are
  what lets a collection allocate nothing).
- **l / k, the young space on top of the limit** (`TOIT_SANDBOX_GC_YOUNG_LIMIT=1`
  every trusted heap, `=2` trusted containers only: `rust_gc_adjust_limit`):
  a trusted heap's limit after a full collection is its doubled heap plus
  its young space (the C++ collector's new space is outside the old space's
  limit). Without it a small heap (service20x2's clients: 3 KB live, 2-5
  pages) is at its limit whenever free memory is below the growth mark
  (room 0), and every collection is a full one at the limit (the clients:
  236-325 full collections each, 1-10 minor ones).

Not cut: the page pool (already off), the spare page (trusted heaps keep
none), the full collection's tables (1-1.3 KB per heap; they are the
reviewed "a collection allocates nothing" rule's), a smaller slot room
(256 words: stage 1's fallbacks).

**One run each** (A = the stage 4 configuration, mem build; 6 trusted =
GC Mcyc over the six trusted workloads against gen's 1,495; start = the
`GENDRV start` line; tables = the collector tables at the driver's end,
two heaps; `logs/e1-mem-x-me-y0a25+ms.fs.pd*-gendrv-r1.txt`):

| A + | start free B | tables at the end B | 6 trusted Mcyc (x gen) | service20x2 | clients' full / minor collections |
|---|---:|---:|---:|---:|---|
| (none) | 70,640 | 10,124 | 2,320 (1.55) | 735 (4.08) | 303/7, 336/1 |
| y | 81,432 | 8,276 | 2,194 (1.47) | 659 (3.66) | |
| s | 84,136 | 8,188 | 2,234 (1.49) | 643 (3.57) | |
| t | 70,632 | 2,472 | 2,195 (1.47) | 659 (3.66) | |
| y s t, without the message refusal | 85,472 | 7,908 | 2,176 (1.46) | 736 (4.09) | |
| y s t | 97,824 | 7,980 | 2,217 (1.48) | 598 (3.32) | 246/6, 244/5 |
| y s T | **103,496** | 2,416 | 2,341 (1.57) | 552 (3.06) | 63/70, 273/3 |
| y s T l | 82,656 | 2,508 | **1,933 (1.29)** | **448 (2.48)** | 60/113, 80/108 |

Single runs move by up to about 10 % (alloc20x3 483-724 Mcyc between
runs of near-identical configurations); the start memory is exact (the
same to within 100 B between runs and boards). Reading: y and s each give
11-14 KB at the start; the message refusal is what frees the system
process's dead image chunks (+12 KB: external arrays 19.2 KB -> 2.8 KB);
T removes the idle heaps' minor tables (+5.7 KB at the start, -5.5 KB at
the end); l converts the small heaps' full collections at the limit into
minor ones (service20x2 -25 %) but raises the system process's limit too,
which then holds 8 pages at the start again (-21 KB). Hence k (l for trusted
containers only): **y s T k** is the configuration measured in section 29.

## 28. The system process's out-of-memory restart [reproduced, cause found, fixed]

**Reproduced** with A (stage 4's configuration, the mem build) in a
15-minute soak on e2 (`logs/e2-mem-x-me-y0a25+ms.fs.pd-soak-r1.txt`): one
"Out of memory in system process; restarting to attempt to recover." after
round 9, as stage 4's A and C soaks on e1 (after rounds 11 and 12).

**What failed.** The system process's stack growth ("out of memory in
'stack grow' 81:121": a 121-word stack, 484 B) while dl90 was dying of its
own out-of-memory (heap report just before: dl90 at 21 pages, 82 KB used;
the system heap 9.8 KB free, largest block 2.3 KB). The system process's
`MEMHEAP` at that moment: 8 pages, **all old** (8 old pages, 28.5 KB of
their 32 KB used, no page since its last collection), tables 4.4 KB, no
collection skipped for want of tables (`[rust-gc-tables] system ...
skipped=0`), limit 0 (the retry runs under the hard limit only, so its
`max_external_allocation` is unlimited).

**Why the system process could not be helped.** After every collection
of a heap with generations the young space starts on a fresh page: the
allocation window is closed at the last old page's top
(`rust_gen_fresh_page`, T2: "never the tail of a kept page"), so the next
allocation takes a new page in `copying_allocate_slow`. Only when the
heap's own limit or quota refuses that page does the glue reopen the last
old page's tail (the reviewed rule: the next collection is then a full
one, E6). When the **system heap** refuses it (`allocate_chunk` returns
null), the allocation failed, although the last old page had about 4 KB
free after the collection. Every collection of the GC-and-retry protocol
(the last one trying hard: every process collected) ends the same way: a
full collection leaves the free room at the old pages' tails and closes
the window again [inferred from the code and the `MEMHEAP` state; the
system process's collections are not logged one by one]. In the system
process that is the restart (`report_allocation_failure`). Not the
cross-process collection at the floor (trusted heaps have none), not
target pages held by the system process (its 8 pages hold 28.5 KB of
data), not tables (none skipped, none failed for the system process), not
a page held by a user heap that a collection could give back (dl90 held 21
pages of live data: it was dying of its own out-of-memory). The C++ collector does not have the problem (its new space
is a page it keeps, and a scavenge needs no new memory), nor the
compacting collector without generations (after a collection it allocates
on at the top of the last kept page).

**Fix** (glue, inside the reviewed rules; commit cadce845f, under the
experiment option): in `TwoSpaceHeap::copying_allocate_slow`, when the
system heap refuses the fresh page while the window is closed at the last
old page's top (`copying_pages_since_gc_ == 0`, generations active, the
object fits the tail), the tail is reopened exactly as at the heap's limit:
no page is added, `rust_gen_full_next_` is set (why: page), so no minor
collection runs before a full collection that ran (`rust_gen_minor_allowed`,
E6); the closed-bytes count is put back. No rule changes: the reopening at
a refused page is the reviewed tail-reopening (T2 with E6) at one more
place where the fresh page can't be had. The same defect is in the hosts'
code (the hosts' text was left unchanged here; the line belongs in the
generations' glue for every build once the texts are approved, with the
heap-quota-rust jobs re-run).

The reviewed evacuation margin (`rust_evac_room`: the start bytes stay
free above the growth mark) applies to sandboxed heaps only; a trusted
heap's evacuation takes up to `want` target pages (a quarter of its pages
plus two) whatever the system heap has left. It did not cause this restart
(no evacuation in the failing sequence), but it is the same exposure in
another place; a rule that applies the margin to trusted heaps too would
be a policy change (not made: not needed for the soaks below).

**Soaks with the fix** (A with the cuts of section 29: section 29's table).

## 29. Classic ESP32 with the cuts: the table again [measured]

Configurations (mem builds, 3 runs each; gen, comp and A on e1, me on e2:
the two boards agree within 0.2 % for the same firmware, section 21):
`gen` (the C++ collector), `comp` (`rust-inplace-all`), **me** = the
evacuating combined mode without features with the cuts, **A** = me +
mark-scan, fused-slide, page-bounds with the cuts. The cuts: y s T k u
(sections 27, 28: the young space `clamp(old / 2, 8, 32 KB)` with its
external share and the message refusal, for trusted heaps only (u); no
room for the system process; the minor tables given back after every minor
collection; the young space on top of a trusted container's doubled limit;
the slot buffer's words; and the tail fix of section 28).
`logs/e1-mem-x-gen-gendrv-r*.txt`, `e1-mem-x-comp-*`,
`e2-mem-x-me-y0a25@ysTkuF-*`, `e1-mem-x-me-y0a25+ms.fs.pd@ysTkuF-*`.

GC Mcyc (median of 3; x gen); `*` = out of memory in every run:

| config | dl30 | dl60 | dl90 | alloc30 | steady40 | alloc20x3 | service20x2 | gc-strings | gc-worker | **6 trusted** |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| gen | 309 | 388 | 130* | 187 | 31 | 400 | 180 | 43 | 437 | **1,496** |
| comp | 1,415 (4.58) | 1,396 (3.60) | 956 | 693 (3.70) | 326 (10.6) | 1,601 (4.00) | 1,139 (6.31) | 62 (1.45) | 587 (1.34) | **6,570 (4.39)** |
| me (cuts) | 378 (1.22) | 405 (1.04) | 643 | 302 (1.61) | 54 (1.74) | 610 (1.53) | 495 (2.75) | 70 (1.63) | 637 (1.46) | **2,244 (1.50)** |
| **A (cuts)** | 326 (1.06) | 363 (0.94) | 521 | 266 (1.42) | 39 (1.27) | 568 (1.42) | 495 (2.74) | 60 (1.39) | 657 (1.50) | **2,058 (1.38)** |
| stage 4 A (no cuts, e1) | 408 (1.31) | 476 (1.22) | 299* | 241 (1.34) | 186 (6.55) | 612 (1.63) | 680 (3.71) | 60 (1.44) | 599 (1.40) | 2,602 (1.77) |

| config | free at the driver's start B (`GENDRV` line, min-max) | least free at a collection KB | longest ms (6 / all) | sum of peaks KB (6) | wall s (6; spread per workload) | dl60 / dl90 completed |
|---|---|---:|---|---:|---|---|
| gen | 106,528-106,640 | 4.2 | 11.6 / 16.3 | 428 | 49.77 (0-0.3 %) | 3/3 / 0/3 |
| comp | 87,488-95,856 | 1.5 | 25.2 / 35.4 | 436 | 68.57 (0-4 %) | 3/3 / 3/3 |
| me (cuts) | 99,352-103,376 | 1.8 | 26.4 / 35.2 | 580 | 54.16 (0-4 %) | 3/3 / 3/3 |
| **A (cuts)** | **99,352-103,376** | 0.1 | 22.8 / 31.5 | 584 | 51.21 (0-3 %) | 3/3 / 3/3 |
| stage 4 A | 70,936-75,192 | 3.7 | 22.4 / 30.4 | 512 | 58.54 | 3/3 / 0/3 |

*(Wall column corrected 2026-12-16, stage 7: `gen` here is the C++
collector in the experimental build; the DEFAULT firmware runs the six
workloads in 43.8 s. The wall times of separately built firmware differ by
up to 12 % with where the program images land (section 37); section 38
compares at the default firmware's placement.)*

(The start memory is 103.4 KB in the first run after a flash and 99.4 KB
after a reset, in every configuration with the cuts; gen's does not move.
The heap report a moment later says 95.2-99.2 KB: a page is taken between
the two lines [which heap's, not traced].)

**Soaks with the fix** (A with the cuts; 15 minutes each, the gendrv list
again and again; `logs/e2-mem-x-me-y0a25+ms.fs.pd@ysTkF-soak-r1.txt`
(the cuts without u, the gcload knob that only touches sandboxed heaps) and
`logs/e1-mem-x-me-y0a25+ms.fs.pd@ysTkuF-soak-r[123].txt`):

| soak | board | boots | rounds | failed (not dl90) | dl90 out of memory | system-process OOM restarts | free after a round KB (first -> last) |
|---|---|---:|---:|---|---:|---:|---|
| A without cuts or fix (stage 4's configuration, section 28) | e2 | 2 | 9, restart, 8 | 0 | 18 | **1** | 92 -> 80 (first round of the first boot, last of the second) |
| A, cuts y s T k, fix | e2 | 1 | 13 | 1 (dl60) | 13 | 0 | 106 -> 81 |
| A, cuts y s T k u, fix, run 1 | e1 | 1 | 13 | 0 | 11 | 0 | 106 -> 81 |
| run 2 | e1 | 1 | 13 | 1 (dl60) | 13 | 0 | 106 -> 81 |
| run 3 | e1 | 1 | 13 | 1 (dl60) | 13 | 0 | 106 -> 81 |

No restart, panic, Guru Meditation or stack overflow in the four soaks
with the fix (60 minutes, 52 rounds, 504 workloads); dl60 ran out of
memory (exit 1, by design) in 3 of 52 rounds (the C++ collector: 4 of 16
in stage 4), dl90 in most rounds after the first ones (the free memory
after a round drifts down by about 2 KB per round with every collector,
section 22). One soak per configuration is not a proof that the restart is
gone: before the fix it came once per 13-15 minutes (3 soaks, 3 restarts:
stage 4's A and C, and section 28's); with it, none in 60 minutes.

**Against the target** (A within 1.2x of the C++ collector's GC cycles,
start memory within 8 KB of the C++ build's): **the start memory is met**
(99.4-103.4 KB against 106.5 KB: 3.1-7.2 KB less), **the cycles are not**:
1.38x over the six trusted workloads (stage 4: 1.77x); dl30 and dl60 are at
parity (1.06x, 0.94x) and dl90 now completes in every run (the C++
collector never does), steady40 went from 6.6x to 1.3x. What remains
(+562 Mcyc over gen's 1,496; 1.2x would be 1,795):
- **service20x2: +315 Mcyc** (2.74x). A provider (20 KB live, 18-22 pages)
  and two clients (3 KB live, 2-5 pages) calling it: every heap collects
  about as often as the C++ collector's (the clients 190-200 collections
  each against 170 scavenges; with k half of them are minor now, before
  almost all were full collections at the limit), but each collection costs
  about three times a scavenge (a client's minor collection 650 kcyc, a
  full one 550, a C++ scavenge 210); the provider's 50 full collections
  (115 Mcyc) are at the limit or a refused page.
- **alloc20x3: +168 Mcyc** (1.42x): three 20 KB heaps, 418 minor
  collections each (as many as before the cuts), 450 kcyc each against the
  C++ collector's 2,540 scavenges of about 150; aged in 95 % of them.
- **alloc30 +79, steady40 +8, dl30 +17, dl60 -25 Mcyc.**
So the remaining gap is the **cost of one proved collection on this chip**,
not the number of collections or the memory: on the classic ESP32 a minor
collection of a 2-3-page young space costs 450-650 kcyc, three times a
one-page scavenge (on the C6 the same collection costs 57-180 kcyc, stage
2, about twice a scavenge). The collector runs from flash and the classic
ESP32's flash cache is the suspect [not measured: no cache-miss counter
was read; the C++ collector's hot paths are also in flash, so the
difference would be code size and locality]. A larger young space does
not buy it back: A with the cuts and a 16 KB minimum young space (`z`
instead of `y`; 2 runs on e2) spent 2,083 Mcyc (1.39x) and started with
91,048-95,088 B (8 KB less). What would close it: the C6's per-collection
costs (the hot collector code in IRAM, or the speed features that need a
larger stack: C's mark stack, which overflows the BLE task, or B's).

## 30. Changed glue, checks, boards, what remains

**Source changes** (commits 26504f9a3, 8182edc69, cadce845f, 82d6a089e,
864e71a0c; every line under `TOIT_SANDBOX_RUST_GC_EXPERIMENT`, the last
four also under `TOIT_SANDBOX_RUST_GC_GEN`; knobs default off except the
slot-buffer words and the tail fix, which are on in every experimental
build). Functions whose text changed, for the model-checker jobs later
(list only; no harness was run or changed):
- `src/sandbox_gc.cc`: `rust_gc_knob` (the experiment's string may set
  the trusted-heap knobs), `TwoSpaceHeap::rust_gc_adjust_limit` (k/l),
  `SandboxRustCollector::collect_minor` (the slot-buffer words),
  `TwoSpaceHeap::copying_allocate_slow` (the young trigger's external
  share; the tail reopening at a refused page, section 28),
  `TwoSpaceHeap::collect` (the minor tables given back; the external
  base), and new: `rust_gen_young_ext`, `rust_gen_tables_free`,
  `rust_gen_young_limit`, `rust_gen_young_trusted_only`,
  `TwoSpaceHeap::rust_gen_young_taken`, `TwoSpaceHeap::rust_gen_drop_tables`,
  `TwoSpaceHeap::rust_gen_external_refused`;
- `src/process.cc`: `Process::adopt_external_allocations`;
  `src/process.h`: `Process::should_allow_external_allocation`;
  `src/heap.h`: `ObjectHeap::rust_gen_external_refused` (forwarding);
  `src/third_party/dartino/two_space_heap.h`: the new members.
No proof, statement, PROPOSED text, harness or trusted text changed. The
rules used: T2's fresh page and tail reopening with E6 (section 28), the
trusted-heap policy knobs (room, limit, growth: policy, not reviewed
texts); the message refusal uses the GC-and-retry protocol's existing
`EXTERNALS_NO_ROOM` path (a heap with a quota already takes it).

**Checks.**
- Default device build unchanged: the default classic-ESP32 firmware
  (`f2`) at this branch's head against the base 93d979d59
  (`scripts/build-default.sh`, `scripts/cmp-loaded.sh f2base f2`): **17
  loaded sections identical** (the version string is pinned;
  `logs/cmp-loaded.log`). The default device staticlib
  (`gc-generational/cmpcode.sh`, xtensa-esp32 and thumbv7m): identical
  (`logs/cmpcode.log`; nothing under `verified/` but this file changed).
- Hosts: `TOIT_SANDBOX_RUST_GC_EXPERIMENT` is defined for embedded builds
  only (`verified/CMakeLists.txt`), and every change is under it, so the
  hosts' preprocessed text is the base's.
- Device runs: every gendrv boot ran the list to the end, no panic, reset,
  Guru Meditation, FATAL or verifier failure (`chain-mem-e[12].out`,
  `faults` column); out of memory only where the tables say so (dl90 with
  gen; one dl60 in a soak; me's alloc20x3 in one run of the stage 4
  configuration, section 26).
- The measurement patch (`scripts/mem.patch`) was never committed (`git
  diff 93d979d59 -- src` has no `mem_state`, `MEMHEAP` or tag-5 line).

**Boards and coordination.** Both classic boards were used under the
shared lease (`~/tmp/esp32-use`, owner agent2; one claim per capture,
released at its end, heartbeat renewals every 2 minutes) with the lines
in `~/tmp/esp32-use2.txt`; the other agent's file showed no use during
this stage (its last line: finished using e2 at 09:40:56 UTC). Every
flash after `guard.sh` (allow-list, chip type and MAC), full erase, no
WiFi, no BLE, no flash read or dump. e2 erased at 12:06 UTC; e1 erased at 12:48 UTC after section
29's soaks. The C6 boards, the H2 and the CH340
device were not touched.

**What remains.**
- The per-collection cost on the classic ESP32 (section 29: a proved
  minor collection is about three times a scavenge there, twice on the
  C6): measure where it goes (the phase patch of stage 2 on the classic
  ESP32; a flash-cache miss count) and try the collector's hot code in
  IRAM. This is the remaining 1.38x -> 1.2x.
- The cuts are knobs; a device default would fold y s T k u into the
  generations' policy (and the tail fix into the hosts' glue, with the
  heap-quota-rust jobs re-run): an owner's decision, after the texts.
- A trusted heap's evacuation takes target pages without the margin the
  reviewed rule keeps for sandboxed heaps (section 28): not changed.
- C (512-entry mark stack) was not run (it overflows the BLE task).

# Stage 6: what one proved collection costs on the classic ESP32 (branch `gc/esp32-cost`)

Branch `gc/esp32-cost` from `gc/esp32-memory` (47aeba137), a SIDE,
MEASUREMENT branch. Everything trusted stayed PROPOSED (in force since
2026-12-19); no proof, statement, assumption text, model-checker harness or
Rust source of the collector changed. The build changes are EXPERIMENTAL only (Kconfig strings
under `TOIT_SANDBOX_RUST_GC_EXPERIMENT`, empty by default; section 36);
the default firmware and the default device staticlib are byte-identical
(section 36). Durable copy, scripts and logs:
`opentoit-sandbox-artifacts/gc-gen-device/cost/` (`README.md` there).
Boards: the two classic ESP32 (e1, e2) and the C6 `...5959032636` (c6),
under the shared lease, `guard.sh` before every flash; no WiFi, no BLE.

Configurations (all `x-` builds of stage 5 unless named otherwise): `gen`
= the C++ collector in the experimental build (stage 5's reference);
`f2st` = the DEFAULT firmware with the GC statistics only (the product's
C++ collector: no proved collector linked); **A** = stage 5's
configuration A with the cuts (`me-y0a25+ms.fs.pd@ysTkuF`). Firmware
names with a prefix: `costi-`/`costd-`/`costw-` = the measurement patch
(below), `ir-`/`irg-`/`irh-`/`irf-` = IRAM placements, `pin-` = the
collector pinned in flash, `o3-` = the collector crate at opt-level 3,
`pad20-` = the VM's flash code shifted by 20 bytes (layout check).

## 31. Where the two collectors' code lives [map evidence]

**Neither collector runs from IRAM.** IRAM (0x40080000-0x4009ffff, 131,072
B) holds 129,516 B in every firmware of this stage without the SRAM1
option (`_iram_end` 0x4009f9ec: 1,556 B free); its largest users are the
verified core's loop and IRAM functions (`libtoit_rust_device.a`, 31.1 KB),
the Bluetooth controller (`libbtdm_app.a`, 21.9 KB), `esp_hw_support`
(10.4 KB), the PHY (9.0 KB) and `spi_flash` (8.3 KB) (`f2st` map). No
function of either collector is among them.

- **The C++ scavenger is in the pinned hot flash code** (Kconfig
  `TOIT_PIN_HOT_FLASH_CODE`, `hot_flash_functions.txt` group A: the run
  time's hottest flash code, 14 KB of code at 0x400d0020, one cache way).
  Default firmware (`f2`, and `f2st`): `ObjectHeap::gc` 0x400d0f98,
  `TwoSpaceHeap::do_scavenge` 0x400d0c9c, `ScavengeVisitor::do_roots`
  0x400d15f4, `clone_into_space<SemiSpace>` 0x400d1abc,
  `HeapObject::roots_do` 0x400d1748, `Stack::roots_do` 0x400d1ddc,
  `OldSpace::visit_remembered_set` 0x400d1b80, `SemiSpace::complete_scavenge`
  0x400d1f44, `swap_semi_spaces` 0x400d201c, `collect_new_space` 0x400d3298,
  `ObjectHeap::iterate_roots` 0x400d2f34, `MarkingVisitor::do_roots`
  0x400d1994. The old-space mark-compact is unpinned flash
  (`perform_garbage_collection` 0x400f5b4c, `CompactingVisitor::visit`
  0x400f526c, `OldSpace::sweep` 0x400f578c).
- **The proved collector is in unpinned flash.** A (`x-` build, no
  statistics patch): the `toit_gc` crate is 26 out-of-line functions,
  9,693 B, at 0x401bf4a8-0x401c19ff (`collect_ip` 1,985 B, `trace_ip`
  1,727, `toit_gc_collect_evacuate` 1,724, `toit_gc_collect_minor` 836,
  the mark functions 902, the rest 2.5 KB) plus `space::find_page` and
  `check_ftab` at 0x401e451c; everything else of it is inlined into
  these. Its C++ glue (`src/sandbox_gc.cc`) is unpinned flash at
  0x4010c2c0-0x4010f9xx: `TwoSpaceHeap::collect` 2,617 B,
  `SandboxRustCollector::collect_minor` 2,063, `::collect` 1,731,
  `copying_allocate_slow` 1,266, the `rust_gen_*` helpers about 2 KB.
  (`TOIT_SANDBOX_RUST_GC_PIN`, which pins the compacting collector's
  functions after the hot code, is off in every earlier stage's build.)
- The flash is DIO at 40 MHz (`CONFIG_ESPTOOLPY_FLASHMODE_DIO`,
  `FLASHFREQ_40M`); the cache is 32 KB per CPU, two-way, 32-byte lines,
  shared by code, rodata and the program images.

So the stage 5 suspicion was half right: the C++ hot path is not in IRAM
either, but it sits in the pinned group that the interpreter's hottest
code shares (deterministic sets), while the proved collector and its glue
are 22 KB of unpinned flash code that every collection fetches cold.

## 32. Per-phase cycles, instructions and stalls [measured]

**Method.** The stage 2 phase ticks (`scripts/mkpatch.sh`, MEASUREMENT
ONLY, never committed) plus the Xtensa performance monitor per phase
(`scripts/pm.awk`): PM0 counts retired instructions, PM1 one event per
firmware: `costi` = i-stall busy (instruction fetch stalled on a busy
instruction memory: the flash-cache misses of code; cycles), `costd` =
d-stall busy (the same for data: rodata and program images; cycles),
`costw` = window overflow/underflow exceptions (count). A collection
whose phases do not add up to its cycles (it moved to the other core) is
left out of the phase sums (`phn`); lines that the two cores printed into
each other are dropped (`cost.awk`). On the C6 (single core, no such
counter) the same patch gives cycles per phase. One run per firmware on
the classic ESP32 (e1), two on the C6 (`gendrv-c6`, ballast to 128 KB
free); per-collection means over hundreds of collections
(`scripts/phrow.sh`, `phcmp.sh`; logs `e1-cost{i,d,w}-*`, `c6-costi-*`).

**Per collection, the minor collection against the scavenge** (kcyc =
kilocycles; 240 MHz classic, 160 MHz C6; i-stall and d-stall in
kilocycles; "other" = cycles minus instructions minus both stalls):

| workload | collection | C6 kcyc | classic kcyc | kins | i-stall | d-stall | other | young pages |
|---|---|---:|---:|---:|---:|---:|---:|---:|
| alloc30 | A minor | 152.7 | 315.0 | 77.5 | 175.8 | 18.5 | 43.2 | 2.00 |
| alloc30 | C++ scavenge (gen) | 62.7 | 136.1 | 22.3 | 90.6 | 8.1 | 15.1 | 1 |
| alloc30 | C++ scavenge (f2st, default) | | 116.3 | 22.3 | 71.0 | | | 1 |
| steady40 | A minor | 60.4 | 160.1 | 50.3 | 65.4 | 12.6 | 31.8 | 2.00 |
| steady40 | C++ scavenge (gen) | 25.6 | 61.8 | 19.3 | 22.8 | 3.0 | 16.7 | 1 |
| dl60 | A minor | 253.0 | 416.9 | 173.8 | 120.0 | 14.4 | 108.7 | 4.09 |
| dl60 | C++ scavenge (gen) | 80.8 | 150.4 | 51.6 | 49.0 | 4.7 | 45.1 | 1 |
| alloc20x3 | A minor | 138.5 | 400.8 | 73.4 | 267.1 | 26.8 | 33.5 | 2.00 |
| alloc20x3 | C++ scavenge (gen) | 61.8 | 197.1 | 21.8 | 151.0 | 13.0 | 11.3 | 1 |
| service20x2 | A minor | 183.6 | 659.5 | 144.4 | 402.3 | 36.0 | 76.8 | 2.09 |
| service20x2 | C++ scavenge (gen) | 112.3 | 319.4 | 59.5 | 190.6 | 21.3 | 48.0 | 1 |
| dl60 | A compaction | 3,550.8 | 4,818.9 | 2,858.4 | 136.4 | 15.8 | 1,808.3 | |

Window exceptions: under 100 per collection in every row (minor and
scavenge alike; a dl60 compaction about 100): **not a cause**.

Reading:
- **The ratio is NOT a classic-ESP32 property.** Per collection the proved
  minor collection costs 2.2-3.1x a scavenge on the C6 too (alloc30 2.4x,
  steady40 2.4x, dl60 3.1x, alloc20x3 2.2x, service20x2 1.6x) and
  2.0-2.8x on the classic ESP32 (2.3, 2.6, 2.8, 2.0, 2.1x), in the same
  configuration. The "twice on the C6" of stage 2 compared configuration
  `me` without cuts (a one-page minor collection, section 12) with a
  one-page scavenge; with A's cuts (`y`: the young space `clamp(old/2, 8,
  32 KB)`) a minor collection collects 2-4 young pages, a scavenge one
  (the C++ new space is one 4 KB page). **Per young page** the minor
  collection costs 0.7-1.3x a scavenge on both chips (classic: alloc30
  157 against 136 kcyc, steady40 80 / 62, dl60 102 / 150, alloc20x3 200 /
  197, service20x2 316 / 319).
- **On the classic ESP32 both collectors stall on code fetches**: i-stall
  is 29-67 % of the cycles of every minor collection and 33-77 % of every
  scavenge (even from the pinned group: the interpreter evicts it between
  collections). Instructions per collection: the minor collection 2.4-3.5x
  a scavenge (its two to four pages, plus fixed work: section 14's glue,
  the checks and the card scan of every old page); cycles not explained by
  instructions and stalls: 1.5-1.9 cycles per instruction for both. Data stalls are
  4-9 % (both).
- **The fixed part is mostly cold code**: in alloc30 the glue before the
  proved call (84 kcyc, 20 kins, 43 kcyc i-stall), the checks (21.5 kcyc
  for 0.8 kins: 20 kcyc of it i-stall: the first touch of the crate's
  code) and the glue after (52 kcyc, 6 kins, 39 kcyc i-stall) are half of
  the 315 kcyc.
- **Two cores make it worse for both**: alloc20x3 (three heaps on two
  cores) and service20x2 (provider and clients) stall 1.5-2.3x more per
  collection than the single-process alloc30 (the other core's misses
  contend for the same SPI flash), and the classic/C6 cycle ratio of a
  minor collection rises from 2.1 (alloc30) to 3.6 (service20x2); the
  scavenge's from 2.2 to 2.8. The proved collector touches more code per
  collection, so it pays more.
- **Compactions are instruction-bound** (dl60: 2.86 M instructions, 3 %
  i-stall), at 1.36x the C6's cycles (in time 0.9x).

**What the totals are made of** (GC Mcyc by kind per workload, one run
each: C6 `costi` 2 runs, classic e2 plain builds 3 runs; `kinds.awk`):

| workload | C6 gen | C6 A (minor / full) | classic gen | classic A (minor / full) |
|---|---:|---|---:|---|
| alloc30 | 105 | 128 (127 / 1) | 200 | 245 (243 / 1) |
| steady40 | 16 | 18 (17 / 1) | 30 | 52 (51 / 1) |
| alloc20x3 | 159 | 183 (171 / 13) | 428 | 465 (439 / 26) |
| service20x2 | 93 | 151 (72 / 79: 78 compactions) | 178 | 464 (240 / 225: 227 compactions) |
| dl30 | 242 | 157 (69 / 88) | 347 | 379 (158 / 221) |
| dl60 | 297 | 201 (48 / 153) | 396 | 358 (92 / 266) |

The single-heap and allocation workloads keep the C6's ratio on the
classic ESP32 (alloc30 1.22x on both, alloc20x3 1.15 / 1.09x); the gap
of the classic ESP32 is service20x2 (+286 Mcyc of the 413 by which A
exceeds gen over the six trusted workloads): 227 compactions against the
C6's 78 (the heaps run at their limit in the classic ESP32's memory:
section 29) and minor collections at 3.3x the C6's cycles (the two-core
stalls above).

## 33. The IRAM experiment, pinning, and the layout check [measured]

**Mechanism (linker side only).** The Rust code: Kconfig
`TOIT_SANDBOX_RUST_GC_EXPERIMENT_IRAM` (regular expressions for the crate's
functions) renames their `.text`/`.literal` sections to `.iram1.toit_gc.*`
in the device library (`localize-libm.cmake`, the step that already moves
the core's loop and IRAM functions); the glue: Kconfig
`TOIT_SANDBOX_RUST_GC_EXPERIMENT_IRAM_GLUE` renames C++ functions' sections
in `libtoit_vm.a` after it is built (`gc_glue_iram.cmake`). No attribute
in any source. With 1,556 B of IRAM free, more needs
`ESP_SYSTEM_ESP32_SRAM1_REGION_AS_IRAM`: the IRAM beyond 0x400a0000 is
taken from the top of the heap (`_heap_end`), byte for byte.

**Code size per function group** (A, `toit_gc`, bytes of code; everything
else is inlined into these): trace and mark 3,334 (`trace_ip` 1,727, the
mark functions 902, `itrace` helpers 385, `find_bracket` 291 (page-bounds'
lookup)); places, update, fused slide and nodes 2,344 (`collect_ip` 1,985,
`node_word`, `dest_of`, `obj_layout`); sweep 605 (`toit_gc_collect_sweep`,
`sweep_page_d`); evacuation 2,077 (`toit_gc_collect_evacuate` with its copy
and update inlined, `ev_word`, `ev_node_word`, `ev_update_obj`); the minor
entry with gather and scatter 836 (`toit_gc_collect_minor`); the
compaction entry 205; shared lookups 321 (`make_lk`, `kill_key`,
`find_page`, `check_ftab`). Glue of the minor path: `TwoSpaceHeap::collect`
2,617, `collect_minor` 2,063, the `rust_gen_*` helpers about 2 KB; of the
full collections: `SandboxRustCollector::collect` 1,731, `apply_sweep`
558, `rust_sweep_decide` 599, `add_targets` 240.

| variant | placed | collector bytes in IRAM | IRAM over the default (heap lost) |
|---|---|---:|---:|
| irf | what fits the free 1.5 KB: the minor entry, `find_page`, `check_ftab`, `make_lk` | 1,100 | 0 (432 B left) |
| ir | the whole crate (26 functions) | 9,693 | 9,844 (8,288) |
| irh | the minor collection's path: its entry, `collect_ip`, trace and mark, the lookups; glue `TwoSpaceHeap::collect`, `collect_minor`, the `rust_gen_*` helpers | 13,809 | 14,436 (12,880) |
| irg | the whole crate and all its glue | 20,558 | 21,400 (19,844) |
| pin | none: `TOIT_SANDBOX_RUST_GC_PIN` with the generational entries and glue added to the `f2g` list (a 23 KB group after the hot code) | 0 | 0 |
| o3 | none: the crate at opt-level 3 (14 functions, 14,573 B: +4.9 KB) | 0 | 0 |

**Per minor collection** (kcyc / kins / i-stall kcyc, one run each, e1):

| variant | alloc30 | steady40 | dl60 | alloc20x3 | service20x2 |
|---|---|---|---|---|---|
| A (flash) | 315 / 77.5 / 176 | 160 / 50 / 65 | 417 / 174 / 120 | 401 / 73 / 267 | 660 / 144 / 402 |
| irf | 313 / 90 / 153 | 165 / 50 / 72 | 406 / 176 / 106 | 388 / 79 / 244 | 575 / - / 441 |
| ir | 231 / 80 / 87 | 122 / 42 / 42 | 381 / 183 / 66 | 278 / 71 / 146 | 478 / 144 / 215 |
| irh | 168 / 82 / 25 | 125 / 66 / 5 | 294 / 167 / 12 | 181 / 73 / 51 | 327 / 142 / 69 |
| irg | 178 / 88 / 23 | 99 / 50 / 5 | 296 / 166 / 12 | 182 / 77 / 44 | 313 / 142 / 56 |
| pin | 348 / 78 / 209 | 154 / 40 / 78 | 470 / 190 / 144 | 453 / 74 / 318 | 654 / 150 / 385 |
| o3 (flash) | 340 / 68 / 211 | 204 / 48 / 109 | | 473 / 69 / 339 | |
| C++ scavenge (gen) | 136 / 22 / 91 | 62 / 19 / 23 | 150 / 52 / 49 | 197 / 22 / 151 | 319 / 60 / 191 |
| C++ scavenge (f2st) | 116 / 22 / 71 | 47 / 19 / 9 | 123 / 50 / 25 | 159 / 22 / 110 | 272 / 60 / 149 |

The phases of the alloc30 minor collection (kcyc; glue before / checks /
gather / trace / places / update / slide / glue after): A flash 84 / 22 /
35 / 51 / 26 / 6 / 37 / 52; ir 81 / 8 / 31 / 18 / 13 / 4 / 25 / 49; irg
66 / 1 / 30 / 18 / 13 / 4 / 25 / 20; C6 (flash) 43 / 6 / 22 / 25 / 14 / 3
/ 18 / 20. service20x2: A flash 170 / 44 / 70 / 115 / 44 / 13 / 113 / 79;
irg 83 / 2 / 56 / 38 / 20 / 4 / 83 / 25.

- **IRAM removes the code stalls**: with the minor path in IRAM (irh, irg)
  the minor collection costs 43-55 % less (alloc30 315 -> 168-178,
  alloc20x3 401 -> 181, service20x2 660 -> 313-327, steady40 160 ->
  99-125, dl60 417 -> 294); the i-stall drops to 4-28 % of the cycles. The
  Rust code alone (ir) takes half of that (the glue's cold code is the
  other half: glue before and after 136 kcyc in alloc30 with everything
  in flash, 130 with the crate alone in IRAM, 71-86 with the glue too). The minor
  path (irh, 13.8 KB) gains as much as everything (irg, 20.6 KB).
- With it, a proved minor collection is 0.9-2.0x a scavenge per
  collection and 0.5-0.8x per young page on the classic ESP32, about the
  C6's ratios (section 32); the classic/C6 cycle ratio of the alloc30 minor
  collection falls from 2.1 to 1.1-1.2.
- **What fits the default IRAM budget buys nothing** (irf: the checks
  phase 22 -> 8 kcyc, the rest unchanged or worse).
- **Pinning in flash is worse** (pin: +5 to +13 % per minor collection):
  the collector's 23 KB group shares the cache sets of the hot group and
  of everything else; the misses are capacity misses between collections,
  not conflicts that a fixed layout removes.
- **opt-level 3 in flash is worse** (o3: 8-14 % fewer instructions, +20 %
  i-stall); it pays only for instruction-bound work: a dl60 compaction
  4,819 -> 4,310 kcyc (-11 %), but the code is 4.9 KB larger (in IRAM:
  4.9 KB more heap).

**Layout-noise check** (the VM's flash code shifted by 20 bytes, `PAD=20`,
3 runs each; e2 unless noted): A in flash 1,961 -> 2,027 Mcyc over the six
trusted workloads (+3.4 %; alloc20x3 519 -> 555, +7 %; service20x2 459 ->
480, +5 %; wall 51.11 -> 51.58 s); A with the crate in IRAM (ir, e1) 1,850
-> 1,854 (+0.2 %; every workload within 3 %, wall 49.52 -> 49.79 s). The
GC cycles in IRAM do not move with the layout; in flash they move by up to
7 % per workload.

## 34. Other causes checked [measured, inspected]

- **Window exceptions** (Xtensa register windows, PM1 = 5/0x0020): under
  100 per minor collection or scavenge, about 100 per dl60 compaction: the
  proved code's deeper call chains (87 `callx8` in the crate; `trace_ip`
  calls the mark functions out of line at opt-level "s") do not cost
  window overflows here.
- **Data stalls** (rodata, program images; PM1 = 3/0x0010): 4-9 % of a
  collection for both collectors (alloc30 minor 18.5 kcyc, scavenge 8.1).
  The de Bruijn table of `trailing_zeros` is in flash rodata; not a
  measurable cost.
- **The other core**: the classic ESP32 runs a scheduler thread per core;
  in alloc20x3 and service20x2 the other core runs processes while one
  collects, and both cores' cache misses go to the same SPI flash (DIO,
  40 MHz). The stalls per collection rise 1.5-2.3x against the
  single-process alloc30 for both collectors (section 32); with the minor
  path in IRAM the proved collector is out of that contention (service20x2
  minor 660 -> 313-327 kcyc). The heap lock: the collection holds only its
  own heap's mutex; the minor tables given back and taken again after
  every collection (knob T) go through `heap_caps_malloc`/`free`, whose
  `multi_heap` core is in IRAM; part of the glue phases, not separated.
- **NSAU**: rustc (toolchain `toit-esp`, 1.99.0) for
  `xtensa-esp32-none-elf`, whose default target features include `nsa`,
  compiles `u32::leading_zeros` to the bit-smearing and popcount sequence
  (22 instructions with a `mull` and four literal loads) and
  `trailing_zeros` to `x & -x`, `mull` and a byte table: the fork's LLVM
  Xtensa backend has no CTLZ/CTTZ lowering to NSAU (GCC uses `nsau` 473
  times in the same firmware, e.g. in `CompactingVisitor::visit`). No
  reformulation in Rust source reaches NSAU without inline assembly (a
  trusted assumption). The fix belongs in the compiler (toitlang/llvm-project:
  lower `ctlz` to `NSAU` and `cttz(x)` to `31 - NSAU(x & -x)` under
  FeatureNSA): no proof or source change; `mark-scan`'s bit search would
  take about 4 instructions instead of about 10 and a table load. Its
  share is small: the places phase of an alloc30 minor collection is 8 of
  77 kins.
- **Multiplications and divisions**: 12 `mull` in the crate (the de Bruijn
  sites in `trace_ip`, `drain_all`, `collect_ip`, `sweep_page_d`, `vm_ip`,
  the evacuation; `make_lk`), 3 `quou` (only in `toit_gc_collect_evacuate`,
  per page, not per object). Not in a hot loop beyond the bit search.
- **opt-level "s"** (`[profile.device.package.toit_gc]`, Cargo.toml):
  measured with the new experiment string `..._EXPERIMENT_OPT=3` (o3):
  8-17 % fewer instructions, 4.9 KB more code, more i-stalls in flash
  (section 33). Worth having only together with IRAM, at 4.9 KB more IRAM.
- **The experimental build itself**: the default firmware with statistics
  (`f2st`, the product's C++ collector) runs the six trusted workloads in
  43.85 s against 50.91 s for the C++ collector inside the experimental
  build (`gen`), at 0.96x its GC cycles: alloc30 and alloc20x3 take 2.7
  and 3.3 s longer outside the collector (the experimental build's
  allocation paths or its flash layout: not traced). Wall times below are
  compared with `gen` (same build family) and, for the product question,
  with `f2st` too.
  *Traced 2026-12-16 (stage 7, section 37): the flash layout. The
  experimental build's 3.3 KB of extra rodata moves the program images to
  a slow offset modulo the cache's 16 KB way; the mutator executes the
  same instructions (+0.8 %) and stalls more. With its images moved to the
  default's offset `gen` runs in 44.3 s.*

## 35. Result against the C++ collector, and what remains [measured]

**Where the cost goes** (alloc30 minor collection, kcyc per collection;
one run each):

| phase | C6 (flash) | classic, flash | classic, crate in IRAM (ir) | classic, minor path in IRAM (irh) | classic, all in IRAM (irg) | C++ scavenge, classic (gen / f2st) |
|---|---:|---:|---:|---:|---:|---:|
| glue before | 43.2 | 83.8 | 80.8 | 45.9 | 66.0 | 87.7 / 72.1 (set-up, roots) |
| checks | 6.2 | 21.5 | 7.6 | 1.4 | 1.4 | |
| gather (card scan) | 21.5 | 34.7 | 30.9 | 29.6 | 30.0 | 24.7 / 21.0 (remembered set) |
| trace | 25.2 | 51.4 | 18.4 | 21.9 | 18.4 | 7.2 / 6.7 (copy loop) |
| places | 13.8 | 26.3 | 12.7 | 13.0 | 12.7 | |
| update + slide | 21.3 | 42.0 | 29.1 | 30.3 | 29.1 | |
| glue after (with scatter, nodes) | 21.4 | 55.3 | 50.9 | 26.2 | 20.7 | 16.5 / 16.6 |
| **total** | **152.7** | **315.0** | **230.5** | **168.4** | **178.3** | **136.1 / 116.3** |
| of it i-stall | - | 175.8 | 86.5 | 24.7 | 22.7 | 90.6 / 71.0 |
| young pages | 2.00 | 2.00 | 2.00 | 2.00 | 2.00 | 1 |

**Totals** (six trusted workloads and gcload, 3 runs each, medians; e2
unless marked e1; `logs/tables-totals.md`, `logs/tables-start.md`):

| config | 6 trusted GC Mcyc (x gen / x f2st) | dl30 | dl60 | alloc30 | steady40 | alloc20x3 | service20x2 | gc-strings / gc-worker | longest ms (6 / all) | free at the driver's start KB | wall s (6; 3 runs) | heap lost to IRAM |
|---|---|---:|---:|---:|---:|---:|---:|---|---|---|---|---:|
| gen (C++) | 1,548 (1.00 / 1.04) | 318 | 396 | 200 | 30 | 427 | 177 | 40 / 436 | 11.6 / 16.4 | 106.5-106.6 | 50.85-50.96 | 0 |
| f2st (C++, default) | 1,488 (0.96 / 1.00) | 324 | 403 | 184 | 26 | 369 | 182 | 42 / 426 | 11.6 / 16.1 | 107.9-108.0 | 43.83-43.91 | 0 |
| A (flash) | 1,961 (1.27 / 1.32) | 328 | 356 | 243 | 56 | 519 | 459 | 59 / 595 | 23.1 / 31.2 | 99.6-103.6 | 50.81-51.28 | 0 |
| A, pinned | 2,097 (1.35 / 1.41) | 335 | 360 | 279 | 65 | 605 | 452 | 56 / 582 | 23.4 / 31.1 | 99.6-103.6 | 49.98-50.16 | 0 |
| A, opt-level 3 (e1) | 2,029 (1.31 / 1.36) | 309 | 326 | 259 | 62 | 588 | 486 | 60 / 596 | 20.3 / 27.3 | 99.6-103.6 | 52.54-52.77 | 0 |
| A, irf (in the free 1.5 KB) | 1,896 (1.22 / 1.27) | 316 | 319 | 231 | 52 | 526 | 453 | 58 / 577 | 22.7 / 31.0 | 99.3-103.3 | 52.13-52.61 | 0 |
| A, ir (e1) | 1,850 (1.20 / 1.24) | 362 | 451 | 193 | 35 | 384 | 425 | 48 / 515 | 22.1 / 30.2 | 90.9-95.0 | 49.26-49.69 | 8.1 KB |
| **A, irh** | **1,740 (1.12 / 1.17)** | 392 | 442 | 248 | 24 | 264 | 369 | 40 / 497 | 21.9 / 29.3 | 86.4-90.4 | 45.88-47.19 | 12.6 KB |
| A, irg (e1) | 1,701 (1.10 / 1.14) | 283 | 423 | 240 | 36 | 325 | 393 | 36 / 462 | 21.8 / 28.9 | 79.4-83.4 | 47.20-50.12 | 19.4 KB |

(Spread of the GC totals between runs of one firmware: under 3 %; between
layouts in flash up to 7 % per workload (section 33), so A, irf and the
pinned and o3 builds are not distinguishable beyond that. dl90 runs out of
memory in 2-3 of 3 runs with every configuration of these builds, in all
with `gen` and `f2st`.)

**Answer.**
- **Why "three times a scavenge"**: one proved minor collection collects
  2-4 young pages (A's cuts), a C++ scavenge one; per collection the
  ratio is 2-3x on the C6 as well. Per young page the proved minor
  collection costs 0.7-1.3x a scavenge in flash and 0.5-0.8x with its path
  in IRAM. The classic ESP32 adds a large code-fetch cost to BOTH
  collectors (DIO flash at 40 MHz; 29-77 % of the cycles are i-stall), more
  to the proved one (22 KB of unpinned flash code fetched cold at every
  collection, worse while the other core runs), so a proved minor
  collection costs 2.1-3.6x its C6 cycles where a scavenge costs 2.2-2.8x.
- **The C++ collector's hot path is not in IRAM either**: it is in the
  pinned hot flash group (section 31). Moving the proved minor path
  (13.8 KB) into IRAM takes 43-55 % off a minor collection and makes the
  GC cycles layout-independent; pinning it in flash or compiling it at
  opt-level 3 does not help.
- **The 1.2x target**: met in GC cycles only with IRAM taken from the
  heap: irh 1.12x `gen` (1.17x the default firmware's C++ collector), irg
  1.10x (1.14x); the longest collection is unchanged (21.8-21.9 ms against
  11.6: 1.9x) and the wall time is 8 % BELOW `gen` (46.97 s against 50.91;
  7 % above `f2st`'s 43.85; *corrected 2026-12-16, stage 7: both
  comparisons are at different placements of the program images, which
  alone move the total by up to 12 %; at the default firmware's placement
  section 38's table holds*). The start memory then misses stage 5's other
  target (within 8 KB of the C++'s 106.5 KB): irh starts with 86.4-90.4 KB
  (16-20 KB less), irg 79.4-83.4. Without giving up heap (A in flash, irf,
  pinned, o3) the best is 1.22-1.27x.
- **What the heap costs back**: the IRAM placements lose 8-19 KB of heap,
  and dl30/dl60 then make more full collections (irh dl30 392 against 328
  Mcyc, dl60 442 against 356): about half of the IRAM's gain on the other
  workloads is spent there.

**What remains, and what kind of work.**
- *Linker and configuration only* (no proof, no glue): IRAM for the minor
  path (13.8 KB) that does not come out of the heap. Candidates in today's
  IRAM: the Bluetooth controller (21.9 KB; only for firmware without BLE),
  the core's IRAM functions (chosen by the interpreter's time share; a
  trade of interpreter speed against collector speed per byte, to be
  measured with the hot-list method), or a faster flash setting (80 MHz or
  QIO: every miss of both collectors and of the interpreter cheaper; a
  product setting per module, not tried). The crate alone (ir, 9.8 KB)
  gives half of the gain.
- *Glue and policy*: service20x2 stays at 2.1-2.4x with IRAM: 227-420
  compactions of the clients' and provider's heaps at their limits against
  17 C++ mark-compacts, and their number grows with every KB the IRAM
  takes. Fewer full collections at the limit (the small heaps' young space
  and limits under memory pressure) is policy inside the reviewed rules.
- *Proof*: a full collection is instruction-bound at about twice the C++'s
  instructions (a service20x2 compaction 1.33 M instructions, 2.41 Mcyc,
  against a C++ mark-compact's 0.54 M, 1.24 Mcyc), so the longest
  collection stays 1.9x. A faster trace needs the larger mark stack of
  configurations B/C (stack cost, section 19) or new proved speed work.
- *Compiler*: NSAU for `ctlz`/`cttz` in the Xtensa LLVM fork (small).

## 36. Changed build files, checks, boards

**Build changes** (all EXPERIMENTAL, empty or off by default):
- Kconfig `TOIT_SANDBOX_RUST_GC_EXPERIMENT_OPT`, `_IRAM`, `_IRAM_GLUE`
  (strings, depending on `TOIT_SANDBOX_RUST_GC_EXPERIMENT`); the
  component's `CMakeLists.txt` passes them on; `verified/CMakeLists.txt`
  adds the cargo `--config profile.device.package.toit_gc.opt-level=...`
  and `-DGC_IRAM_FUNCTIONS=...` only when they are set (the stamps are
  unchanged when they are empty);
  `verified/vmverify/staticlib/localize-libm.cmake` renames the named
  sections (a new block that runs only with the variable);
  `src/CMakeLists.txt` and the new
  `toolchains/idf/components/toit/gc_glue_iram.cmake` rename the glue's
  sections in `libtoit_vm.a` (POST_BUILD, only with the string).
- `hot_flash_functions.txt`: optional `f2g` entries for the generational
  modes' entries and glue, and the inlined verdicts lambda made optional;
  only firmware with `TOIT_SANDBOX_RUST_GC_PIN` (default off) reads `f2g`
  lines.
- No Rust source, proof, statement, trusted text or harness changed; no
  attribute added; `verified/gc/check.sh` was not needed (no crate source
  or feature changed).

**Checks.**
- Default firmware byte-identical: `f2base` (47aeba137) against `f2`
  (this branch's head): **17 loaded sections identical**
  (`logs/cmp-loaded.log`).
- Default device staticlib (`gc-generational/cmpcode.sh`, xtensa-esp32 and
  thumbv7m): identical after normalization (`logs/cmpcode.log`).
- Every gendrv boot of this stage ran the list to the end: no panic, reset,
  Guru Meditation or verifier failure (the `faults` column of
  `logs/chain-*.out`); dl90 out of memory as in the table.
- The measurement patches (`scripts/cost{i,d,w}.patch`) were never
  committed: `src/heap.cc` and `src/heap.h` are as at 47aeba137.

**Boards and coordination.** e1 and e2 (classic ESP32) and the C6
`...5959032636` under the shared lease (`~/tmp/esp32-use`, owner agent2;
one claim per capture, heartbeat renewals every 2 minutes) with the lines
in `~/tmp/esp32-use2.txt`; the other agent's file showed no use during
this stage (its last line: finished using e2 at 09:40:56 UTC). Every flash
after `guard.sh` (allow-list, chip type and MAC), full erase, no WiFi, no
BLE, no flash read or dump. Left erased: e2 and the C6 at 13:42 UTC, e1 at
13:43 UTC. The other C6, the H2 and the CH340 device were not touched.

# Stage 7: wall time against the default firmware, and the compactions at the limit (branch `gc/esp32-wall`)

Branch `gc/esp32-wall` from `gc/esp32-cost` (fedc199bb), a SIDE,
MEASUREMENT branch. Everything trusted stayed PROPOSED (in force since
2026-12-19); no proof, statement, assumption text, model-checker harness
or trusted text changed. The source change is EXPERIMENTAL only (two policy knobs under
`TOIT_SANDBOX_RUST_GC_EXPERIMENT`, off by default, section 42); the
default firmware and the default device staticlib are byte-identical
(section 42). Durable copy, scripts, programs and logs:
`opentoit-sandbox-artifacts/gc-gen-device/wall/` (`README.md` there).
Boards: the two classic ESP32 (e1, e2) and the C6 `...5959032636`, under
the shared lease, `guard.sh` before every flash; no WiFi, no BLE. All
times at 240 MHz (classic) unless marked.

## 37. Finding 1: the 7 s outside the collector is where the program images land [measured]

**The question** (section 34): the default firmware with statistics
(`f2st`) ran the six trusted workloads in 43.85 s, the C++ collector inside
the experimental build (`gen`, `x-gen`) in 50.91 s at 0.96x its GC cycles;
alloc30 and alloc20x3 took 2.7 and 3.3 s longer outside the collector.

**Reproduced** on e1 with this stage's builds (one run each; the spread of
one firmware's runs is 0-0.3 %): `f2st` 43.82 s (alloc30 10.09, alloc20x3
9.66), `x-gen` 51.03 s (12.79, 13.03).

**Not instructions: flash-cache stalls** (Kconfig `TOIT_HW_PERF`, the
performance monitor per VM activity; `scripts/build-wall.sh hpt:`,
driver `progs/gendrv/gendrv-hp6.toit`: alloc30, alloc20x3 and steady40 six
times each, one counter mode per run, `scripts/hp.sh`; e2). The mutator =
`Interpreter::run` less the collections inside it, in millions:

| workload | build | cycles | instructions | i-stall busy | d-stall busy | rest |
|---|---|---:|---:|---:|---:|---:|
| alloc30 | f2st (hpt) | 2,381 | 781 | 292 | 784 | 524 |
| alloc30 | x-gen (hpt) | 2,639 (+258) | 787 (+0.8 %) | 432 (+140) | 852 (+68) | 568 |
| alloc20x3 (both cores) | f2st (hpt) | 4,595 | 1,179 | 1,240 | 1,630 | 546 |
| alloc20x3 (both cores) | x-gen (hpt) | 5,110 (+515) | 1,187 (+0.7 %) | 1,576 (+336) | 1,783 (+153) | 564 |

The two builds execute the same mutator instructions (+0.7-0.8 %: the
mutator code is the same; the window exceptions are under 1 M in both); the
extra cycles are code and data fetch stalls of the flash cache. Where they
are (the `hp:` builds, `TOIT_HW_PERF_STALL_SAMPLES`: the PC latched every
1,021 stall cycles, `scripts/pcmap.sh`; alloc30): 89 % (f2st) and 93 %
(x-gen) of the data-stall samples are in the interpreter loop
(`step::run_loop`, in IRAM: its reads of the program image in flash:
bytecodes, literals, class tables; 465 K samples against 650 K); the code
stalls are spread over the C++ primitives and allocation functions the
loop calls (`Object::byte_content` 11 K -> 41 K samples, `primitive_blit`
6 K -> 15 K, `Process::allocate_byte_array`, `allocate_internal_string`,
`TwoSpaceHeap::allocate`, ...), most of them in the pinned hot group.

**What else differs, inspected** (the brief's (b)-(d)): `x-gen` has the
proved collector linked (`TOIT_SANDBOX_RUST_GC`, `_ALL`, `_EXPERIMENT`)
but selects the C++ collector at run time. The mode is computed once
(`sandbox_gc_mode` caches it in a static; the `getenv` shim parses the
Kconfig string once); no `getenv` per allocation. The allocation fast path
gains one test of the heap's copying flag (`ObjectHeap::allocate_raw`:
`is_copying()`; `allocate_new_space` tests it only when the page is full),
in every build with the proved collector, the main line's option build
too; `copying_allocate` is never used by a C++ heap. The write barrier is
the same in every build (section 1). `TOIT_GC_DEVICE_STATS` is in both
(`f2st` is the default firmware WITH the statistics). Function sizes: 318
functions differ, by 1-4 bytes in almost all (`Process` and `TwoSpaceHeap`
field offsets); the hot group is the same functions in the same order,
shifted by 24-164 bytes (it starts at 0x400d0020 in both). The scheduler
differs only in `Scheduler::gc` (the cross-process request test, once per
collection). Hence the measured +0.8 % of instructions.

**Layout, systematic in kind, not in sign.** The experimental build's
`.flash.rodata` is 3,312 bytes larger, so the program images, which the
firmware tool appends right after the DROM segment (`tools/firmware.toit`,
`extend-drom`), start 3,312 bytes later: at 1,488 bytes past a 16 KB
boundary instead of 14,560 (the ESP32's cache: 32 KB per CPU, two ways of
16 KB, 32-byte lines, shared by code, rodata and the program images: two
addresses compete when they are equal modulo 16 KB). The build script's
measurement knobs move one thing at a time (`scripts/fw.sh`: `PAD=N` shifts
the VM's flash code by N bytes, `RPAD=N` shifts the rodata after `vm.cc`
and the images by N bytes; neither is committed; one run each, e1; "image
offset" = the end of `.flash.rodata` modulo 16 KB, where the images begin):

| firmware | image offset | six trusted s | alloc30 | alloc20x3 | steady40 |
|---|---:|---:|---:|---:|---:|
| f2st (default) | 14,560 | **43.82** | 10.09 | 9.66 | 3.19 |
| f2st, code +20 B / +44 B | 14,560 | 43.66 / 44.10 | 10.06 / 10.21 | 9.65 / 9.80 | 3.18 |
| f2st, images +3,312 B | 1,488 | 47.74 | 11.60 | 11.50 | 3.16 |
| f2st, images +4,096 B | 2,272 | 49.24 | 12.24 | 12.41 | 3.18 |
| f2st, images +8,192 B | 6,368 | 47.59 | 11.29 | 11.14 | 4.13 |
| f2st, images +11,000 B | 9,176 | 46.54 | 11.13 | 10.90 | 3.18 |
| x-gen (C++ in the experimental build) | 1,488 | **51.03** | 12.79 | 13.03 | 3.28 |
| x-gen, code +20 B / +44 B | 1,488 | 50.43 / 50.03 | 12.51 / 12.44 | 12.71 / 12.59 | 3.29 / 3.26 |
| x-gen, images +784 B | 2,272 | 49.22 | 12.26 | 12.29 | 3.26 |
| x-gen, images +4,096 B | 5,584 | 47.12 | 11.25 | 11.11 | 3.29 |
| x-gen, images +4,880 B | 6,368 | 49.51 | 11.87 | 11.82 | 4.23 |
| x-gen, images +6,000 B | 7,488 | 46.39 | 11.14 | 10.99 | 3.24 |
| x-gen, images +8,192 B | 9,680 | 46.74 | 10.91 | 10.57 | 4.17 |
| x-gen, images +13,072 B (the default's offset) | 14,560 | **44.34** | 10.07 | 9.77 | 3.26 |

- Moving only the images of the DEFAULT firmware to the experimental
  build's offset costs it 3.9 s (+9 %); moving the experimental build's
  images to the default's offset gives back 6.7 s of its 7.2: at the same
  image offset the C++ collector in the experimental build is 0.5 s (1.2 %)
  slower, which its GC cycles (1,548 against 1,488 Mcyc, section 35:
  +0.25 s) and the remaining code-layout differences explain.
- Shifting the code by 20-44 bytes moves the totals by 0.4-1.4 %; the
  image offset moves them by up to 12 %.
- Over the offsets measured the two builds overlap: f2st 43.8-49.2 s
  (five offsets, mean 47.0), x-gen 44.3-51.0 s (seven, mean 47.8). **The
  default firmware sits at the best offset measured, the experimental
  builds near the worst.** At the same four offsets (14,560 / 1,488 /
  2,272 / 6,368) x-gen is +1.2 / +6.9 / 0.0 / +4.0 % above the default
  (mean +3 %): its GC cycles (+4 % of the collector's share, +0.6 % of the
  total) and the code layout, which the image shift does not equalize
  (the code moved by 26 KB). steady40 has its own bad offsets (6,368 and
  9,680: +30 %).

So finding 1 is layout: the experimental build's mutator executes the
default's instructions, and the extra time is flash-cache misses of the
interpreter's program-image reads and of the C++ primitives it calls, set
by where 3.3 KB more rodata puts the images. No glue or build matter under
the experimental option causes it, so there is nothing there to fix; the
hot list is pinned and identical in both. The fix that would remove this
noise for every firmware is in the firmware tool (place the images at a
fixed offset modulo 16 KB, chosen with the hot-list method) and possibly in
the hot list (the hot primitives above); that changes the product
(`tools/firmware.toit`) and was not made here (section 42).

**Main line.** The effect is the main line's: the DEFAULT firmware itself
runs these workloads 6-12 % slower when only its images move (any rodata
change of a few KB does that). The main line's option build
(`TOIT_SANDBOX_RUST_GC`, the proved collector for sandboxed processes,
trusted heaps on the C++ collector; `f2strg`) ran 45.84 s (+4.6 %), and
45.63 s with its images moved to the default's offset, 45.92 / 46.53 s
with its code shifted by 20 / 44 bytes as well: about +1.9 s (+4 %) in
each of these layouts, in alloc30 and alloc20x3 (+0.6-0.8 s each) and
service20x2 (+0.3 s). Its mutator code is a subset of `x-gen`'s (the same
allocation test, the same scheduler change), and `x-gen` at the same image
offset is +0.5 s; so the option's code does not explain it either. It is a
placement this study's two knobs do not move (the rodata before `vm.cc`,
the code outside the VM: not separated). At two other image offsets it is
closer: 49.53 s at 2,272 (the default firmware there: 49.24, +0.6 %) and
48.38 s at 6,368 (47.59, +1.7 %); over the three, 47.85 s against 46.88
(+2 %). So the option build is within the layout noise of the default
but above it at all three offsets: a systematic cost of up to about 2 %
is not excluded by these runs (the C++ collector inside the experimental
build, a superset of its code, is at +1 % at the default's offset and
+0-4 % at the others).

## 38. The wall-time comparisons again, against the default firmware [measured]

Every earlier classic-ESP32 wall time compared firmware whose program
images sat at different offsets modulo 16 KB, and used `gen` (an
experimental build) as the C++ reference. Here every configuration runs
with its images at the DEFAULT firmware's offset (14,560: `RPAD` = the
difference, `scripts/build-wall.sh rpadN:`; `irh` through
`build-iram.sh` with `RPAD`), 3 runs (f2st: e1 and e2; x-gen: 1 run;
the boards agree within 0.2 %), and once more at two other offsets
(2,272 and 6,368, the default firmware's images moved by 4,096 and 8,192
bytes) for the spread. Six trusted workloads, seconds:

| configuration | at the default's offset: median (min-max) | x default | mean over 3 offsets (range) | x default | GC Mcyc, 6 trusted (x default) | earlier statement |
|---|---|---:|---|---:|---:|---|
| C++, default firmware (`f2st`) | 43.90 (43.82-43.95) | 1.00 | 46.88 (43.82-49.24) | 1.00 | 1,487 (1.00) | 43.85 (stage 6) |
| C++ in the experimental build (`x-gen`) | 44.34 (1 run) | 1.01 | 47.69 (44.34-49.51) | 1.02 | 1,551 (1.04) | 49.6-50.9: "the C++ collector" of stages 4-6 |
| proved compacting (`x-comp`) | 63.65 (62.80-64.17) | 1.45 | 66.50 (63.65-68.07) | 1.42 | 6,559 (4.41) | 68.6-69.6 (stages 4-5: +38-40 % against `gen`) |
| A with the cuts (`x-me-y0a25+ms.fs.pd@ysTkuF`) | 48.62 (48.30-48.69) | 1.11 | 50.47 (48.62-51.72) | 1.08 | 1,944 (1.31) | 51.21 (stage 5), 50.81-51.28 (stage 6): "about `gen`" |
| A + the minor path in IRAM (`irh`) | 45.78 (45.10-47.31) | 1.04 | 47.70 (45.78-48.67) | 1.02 | 1,594 (1.07) | 45.88-47.19 (stage 6): "8 % below `gen`, 7 % above `f2st`" |

So against the default firmware, at the same placement of the program
images: the proved compacting collector +45 %, A +11 % (stage 5/6 said
+3 % / at parity against `gen`), A with the minor path in IRAM +4 %; over
three placements +42 %, +8 % and +2 %. A's GC cycles explain 1.9 s of its
4.8 s (1,944 against 1,487 Mcyc at 240 MHz); the rest is service20x2
(+2.4 s, of it 1.1 s GC cycles: the full collections' cross-process
collections and retries suspend the other processes) and alloc30 /
alloc20x3 (+1.2-1.4 s each, of it 0.3-0.8 s GC): mutator time. With the
performance monitor (`hpt-` builds of A and `x-gen`, whose images lie 432
bytes apart, so not fully separated from layout) A's alloc30 mutator runs
1.5 % more instructions (799 against 787 M; the young space's external
accounting) and 12 % more cycles (2,970 against 2,639 M), all of it
stalls (code +98 M, data +232 M cycles): after each collection the
mutator fetches again what the collector's 22 KB of cold flash code and
its tables evicted [inferred: consistent with the numbers, not
isolated]. With the minor path in IRAM alloc30 and alloc20x3 run at
the default's time (10.15 / 9.50 s against 10.09 / 9.66).

## 39. Finding 2: why the full collections ran and why they compacted [measured]

**Method.** A MEASUREMENT-ONLY patch (`scripts/why.patch`, never
committed; firmware `why-...`): per heap, every full collection counted by
why it was a full one (the GCGEN2 reason: generations off, at the limit,
try-hard, a page refused or a tail reopened (E6), a minor collection that
fell back) crossed with why the sweep policy (`rust_sweep_decide`) chose
its kind (sweep; compaction because: try-hard, a bound (WHY_NOPAGE / OOM /
floor, a system refusal, or the system heap below the growth mark: sandbox
floor + headroom, 16 + 16 KB), the quota, small, waste, collected for
another process; evacuation), and by what asked for the collection
(`rust_gc_why_`); and events: tails reopened at the limit / at a refused
page, young pages the system heap refused, why no minor collection ran
(try-hard, E6 owed, at the limit), fallbacks (buffer full or tables
refused), collections run for another process (minor / full). One `GCWHY`
line per heap at its death (`scripts/why.sh` sums them per workload; lines
the other core printed into are dropped and counted: service20x2 lost 5 of
9 in the first build, whose line was printed piecewise; later builds print
it in one call). Configuration A (section 29/35: `me-y0a25+ms.fs.pd@ysTkuF`).

**Classic ESP32 (e2; the one-call build `why2-`, 2 runs) and the C6 (c6,
ballast to 128 KB, 2 runs)**, full collections summed over the workload's
heaps and runs (heap lines kept of all; C++: the GCDEV kinds of `f2st` and
`x-gen` on e1, per run):

| workload | board | fulls | why full: limit / page refused / fallback / off / try-hard | kind: compaction by bound / other process / try-hard / waste; sweep; evacuation | C++ per run: mark-compact / mark-sweep |
|---|---|---:|---|---|---|
| service20x2 | classic (5 of 6) | 327 | 130 / 159 / 23 / 5 / 10 | 269 / 18 / 10 / 0; 26; 4 | 16 / 2 |
| service20x2 | C6 (6 of 6) | 146 | 63 / 76 / 1 / 6 / 0 | 99 / 9 / 0 / 0; 26; 12 | |
| alloc20x3 | classic (7 of 8) | 40 | 14 / 11 / 4 / 7 / 4 | 30 / 2 / 4 / 0; 3; 1 | 4 / 6 |
| alloc20x3 | C6 (8 of 8) | 25 | 9 / 4 / 0 / 8 / 4 | 7 / 3 / 4 / 0; 6; 5 | |
| dl30 | classic | 140 | 118 / 5 / 15 / 2 / 0 | 108 / 0 / 0 / 0; 4; 28 | 81 / 3 |
| dl30 | C6 | 94 | 78 / 10 / 4 / 2 / 0 | 10 / 0 / 0 / 0; 5; 79 | |
| dl60 | classic | 106 | 4 / 85 / 15 / 2 / 0 | 102 / 0 / 0 / 0; 4; 0 | 82 / 3 |
| dl60 | C6 | 85 | 4 / 69 / 10 / 2 / 0 | 70 / 0 / 0 / 0; 2; 13 | |

The first `why` build's 3 runs (service20x2 4 of 9 heap lines kept) give
the same shares: service20x2 limit 38 % / page 50 % / fallback 9 %,
compactions by bound 86 %; alloc20x3 41 full collections per run there
(20 here: this workload's number of full collections varies by run and
build, 25-44 per run in sections 29-35); dl30 every limit collection a
bound compaction in all 3 runs (the 28 evacuations above are one run
whose memory stayed above the growth mark longer).

Events (classic, `why2-`, 2 runs): service20x2 199 young pages refused by
the system heap, 4 tails reopened at a refused page and none at the limit,
164 collections with a full one owed (a refused page or E6), 130 at the
limit, 23 fallbacks (all tables refused, none a full slot buffer), 20 full
and 144 minor collections run for another process; alloc20x3 18 pages
refused, 4 fallbacks (tables), 4 / 10; dl60 136 pages refused, 15
fallbacks (12 a full slot buffer, room 256 words); dl30 7 pages refused,
15 fallbacks (8 buffer). With the stage-5 cut T (the minor tables given
back after every minor collection) a minor collection allocates its
tables again each time, and under memory pressure that allocation fails:
in the first build's alloc20x3 that was 29 of 123 full collections.

Reading:
- **Why a collection is a full one**: on the classic ESP32 a young page the
  system heap refused (page: service20x2 49 %, dl60 80 %, alloc20x3 28 %)
  or the heap's limit (service20x2 40 %, dl30 84 %, alloc20x3 35 %); the
  fallbacks are the stage-5 cut T (tables allocated again under memory
  pressure) and the slot buffer (dl30/dl60). A tail reopened (E6) owed 4 of
  327 (service20x2), 0-2 elsewhere: **the chain "tail reopened -> E6 ->
  full" is not the cause**; neither is the system process's tail fix.
- **Why it compacts: the bound.** 77-96 % of the classic ESP32's full
  collections (service20x2 82 %, dl60 96 %, dl30 77 %, alloc20x3 75 %)
  compact by the reviewed rule "a bound compacts": the system heap had
  refused a page (WHY_NOPAGE) or had less than the growth mark (sandbox
  floor + headroom = 32 KB) free, which on a classic ESP32 running these
  workloads is most of the time. On the C6 with 128 KB free the same limit
  collections of dl30 evacuate (79 of 94); its service20x2 and dl60 page
  refusals compact there too. Collected for another process: 6 %
  (service20x2), try-hard 3 %. The waste rule decided no compaction.
- **Against the C++ collector**: the same workload makes up to 9x as many
  full collections where several heaps share the memory (service20x2 160
  per run against 18; alloc20x3 20-44 against 10) and about as many or
  fewer where one heap runs alone (dl30 70-78 against 84; dl60 53 against 85). The
  multi-heap workloads' heaps hold more memory than the C++'s: in
  service20x2 each client peaked at 40 KB (10 pages; C++: 8 KB) and the
  provider at 92 KB (C++: 72 KB), so the system heap runs out of pages:
  section 40.

## 40. Policy changes inside the reviewed rules [measured]

Each change on configuration A, every reviewed rule unchanged (every
refusal follows a try-hard compaction; a heap collected for another
process compacts; bounds and the quota compact; the quota and floor
margins; T2's fresh page and E6, in force). New knobs, experiment only
(commit 219cf8729; `fw-gen.sh` letters):
- **P** (`TOIT_SANDBOX_GC_PAGE_MINOR=1`, `copying_allocate_slow`): a young
  page the system heap refused no longer owes a full collection when none
  was owed and the young space has pages: the next collection may be a
  minor one (it frees the young pages' garbage and keeps the first freed
  page as the fresh one). E6 is untouched (no old page was allocated into;
  a flag set by a tail reopening stays).
- **L / M** (`TOIT_SANDBOX_GC_LIMIT_MINOR=1/2`, `TwoSpaceHeap::collect`): a
  trusted heap at its limit runs a minor collection while its old space
  (old pages and external memory) and one more page fit the limit, as the
  C++ collector scavenges at any size and collects its old space only when
  the old space reaches the limit (M: also a heap collected for another
  process).

*Correction (2026-12-16, review of `gc/gen-consolidated-3`, finding F5):*
the first sentence's "a heap collected for another process compacts" does
not hold under these knobs, nor in the combined modes without them. A
target of a cross-process collection that does not try hard
(`Scheduler::scan_gc_targets(targets, false)`) runs a minor collection
whenever generations are active, no full collection is owed and it has room
for a page (`TwoSpaceHeap::collect` has no `is_suspended()` test;
`rust_sweep_decide`'s SWEEP_OTHER only decides the kind of a full
collection); L adds a trusted target at its limit whose old space and a page
fit the limit, M every trusted target with young pages whatever its limit.
The measurements of this section stand; the rule, as stated, was not
unchanged (`trusted-texts-for-approval/PENDING-EDITS.md` item 4 carries the
texts' `[[COMBINED]]` qualifier).

Existing knobs: **S** (Kconfig `TOIT_SANDBOX_RUST_GC_TRUSTED_SPARE`: trusted
heaps keep the spare page after a full collection, so the young space
starts in a page in hand), **t** (the minor tables given back only by
try-hard collections, instead of stage 5's T: after every minor
collection), **Z** / **R** (no trusted room / at most 8 KB: a trusted
heap's limit is its doubled heap plus its young space), **a50** (aging 50 %
instead of 25 %).

GC Mcyc (the `why` firmware, so the histograms come with them; x A's;
e2, 2-3 runs; S and t+P on e1; the knob strings move the images by a few
bytes only, the code not at all, except S):

| config | runs | dl30 | dl60 | alloc30 | steady40 | alloc20x3 | service20x2 | gc-strings / gc-worker | 6 trusted | what changed in the histogram |
|---|---:|---:|---:|---:|---:|---:|---:|---|---:|---|
| A | 3 | 326 | 321 | 252 | 57 | 575 | 480 | 60 / 639 | 2,010 (1.00) | section 39 |
| A + P | 3 | 0.99 | 1.03 | 1.06 | 0.95 | 0.95 | 0.90 | 1.08 / 1.01 | 1,953 (0.97) | page-refusal fulls of service20x2 122 -> 18; try-hard compactions 4 -> 37 and fallbacks 22 -> 40 instead: the minor collection after the refusal often leaves the retry without a page, and the GC-and-retry's second attempt compacts every heap |
| A + L | 3 | 0.76 | 0.95 | 1.07 | 0.76 | 1.03 | **1.45** | 1.05 / 1.01 | 2,150 (1.07) | dl90 completes in 3 of 3 runs (A: 0); service20x2: 354 try-hard compactions and 112 full collections for another process (the minor collection at the limit leaves the retry at the limit: second attempt) |
| A + S | 2 (e1) | 1.01 | 0.97 | 1.08 | 0.74 | 1.02 | 1.20 | 1.05 / 1.00 | 2,115 (1.05) | |
| A + t + P | 2 (e1) | 0.81 | 1.10 | 0.97 | 0.91 | 1.30 | 1.39 | 1.12 / 1.02 | 2,326 (1.16) | the kept minor tables (2.8 KB per heap) cost more refusals |
| A + Z | 2 | 1.00 | 1.07 | 1.02 | 0.66 | 0.97 | 1.10 | 1.09 / 1.01 | 2,046 (1.02) | service20x2 (one run, every heap line): limit 84 -> 129 full collections, page refusals 86 -> 85: the clients' smaller limits add collections and the refusals stay |
| A + Z + P | 2 | 0.98 | 1.04 | 1.06 | 0.71 | 0.99 | 1.04 | 1.04 / 1.00 | 2,034 (1.01) | |
| A + R | 2 | 1.00 | 1.07 | 1.02 | 0.69 | 0.96 | 1.15 | 1.05 / 1.00 | 2,065 (1.03) | |
| A, aging 50 | 2 (e1) | 0.86 | 0.96 | 1.15 | 0.74 | **2.53** | 0.90 | 1.12 / 1.01 | 2,804 (1.40) | the three alloc20x3 heaps keep aged pages young near their limits |
| A, aging 50 + P | 2 (e1) | 0.91 | 1.02 | 1.17 | 0.72 | **2.11** | 1.11 | 1.08 / 1.01 | 2,705 (1.35) | |

(The ratios of S and t+P compare e1 runs with A's e2 runs: the two boards
agree within 0.2 % for one firmware, sections 21 and 29.)

Reading:
- **No change inside the rules takes more than 3 % off** the six trusted
  workloads; P, the best, takes 3 % (service20x2 -10 %, alloc20x3 -5 %) and
  adds 3-8 % to dl60, alloc30 and gc-strings: within the per-workload
  noise of these builds (section 33: up to 7 % in flash), but over the 3 %
  the brief allows, so it is not adopted. Each change moves full
  collections from one cause to another: fewer page refusals cost more
  limit collections (Z, R) or try-hard retries (P, L); kept tables or
  spare pages (t, S) cost the memory whose shortage causes the refusals;
  aging 50 % keeps pages young near the limits and doubles alloc20x3.
- **What the rules force.** The compactions are full collections at a
  bound: 86-100 % of them on the classic ESP32 (section 39) compact
  because the system heap is below the growth mark (sandbox floor 16 KB +
  headroom 16 KB) or refused a page: the reviewed rule "bounds compact"
  (GENSWEEP.md 2.4; the sweep review's rule set, unchanged in 8.3). Its
  purpose is that a collection under a memory shortage gives pages back
  (a sweep keeps every page with a live object). **Relaxing it for trusted
  heaps** (sweep instead of compact below the growth mark, the refusal
  rules unchanged) would at most halve the cost of those collections: a
  sweep costs 0.47-0.5x a compaction of the same heap here (service20x2
  575 against 1,234 kcyc; section 12's bins: 0.5x); the compactions are
  about 910 of A's 2,010 Mcyc per run (dl30 264, dl60 328, service20x2 263,
  alloc20x3 58), so A would reach about 1,550 Mcyc (1.04x the default's
  1,487), less what the pages a sweep keeps cost in further refusals [an
  upper bound, not measured: not implemented]. "A heap collected for
  another process compacts" decides 6 % (service20x2) and try-hard 2 %:
  small.
- **Why so many full collections**: the multi-heap workloads' heaps hold
  more memory than the C++'s (whole-page promotion on 2-10-page heaps; the
  trusted room lets each client grow to 40 KB where the C++ client holds
  8 KB), so the system heap runs out; and the classic ESP32 runs below the
  growth mark, where every full collection compacts. The C6 (128 KB free)
  sweeps or evacuates the same limit collections (dl30: 79 of 94
  evacuations). That is the design of whole-page promotion plus the bound
  rule, not a glue defect.

## 41. Result: the classic ESP32 against the default firmware [measured]

The best configuration reached is A itself (section 40: no policy change
inside the reviewed rules beat it by more than 3 % without regressing a
workload by more than that). Images at the default firmware's offset;
medians of 3 runs (e1, e2); "over 3 offsets" = the mean (range) at three
placements of the program images, one run at each but the default's:

| | C++, default firmware (`f2st`) | A (flash) | A + minor path in IRAM (`irh`) |
|---|---|---|---|
| GC Mcyc, six trusted (x default) | 1,487 (1.00) | 1,944 (1.31) | 1,594 (1.07) |
| GC Mcyc, gc-strings / gc-worker (sandboxed, 16 KB quota) | 43 / 426 | 62 / 619 | 41 / 490 |
| wall s, six trusted, at the default's offset | 43.90 (43.82-43.95) | 48.62 (48.30-48.69), +11 % | 45.78 (45.10-47.31), +4 % |
| wall s over 3 offsets | 46.88 (43.82-49.24) | 50.47 (48.62-51.72), +8 % | 47.70 (45.78-48.67), +2 % |
| layout noise (same firmware, image offset only) | 12 % (5 offsets) | 6 % (3) | 6 % (3) |
| longest collection ms (six trusted / all) | 11.6 / 16.1 | 23.2 / 31.3 (2.0x / 1.9x) | 21.9 / 29.2 (1.9x / 1.8x) |
| free at the driver's start KB | 107.9 | 99.6-103.6 | 86.2-90.2 |
| least free at a collection KB | 4.1 | 2.9 | 2.8 |
| dl60 / dl90 completed (runs) | all / none | all / 1 of 3 | all / none |
| toit.bin B (both with the GC statistics) | 1,467,120 | 1,499,280 (+32.2 KB) | 1,499,456 (+32.3 KB) |
| IRAM / heap cost | 0 | 0 | 14.6 KB of IRAM (14.0 KB of it collector code) from SRAM1: 13.1 KB less heap |

**Where the proved generational collector stands on the product
target.** Against the default firmware, at the same placement of the
program images, A costs 1.31x the GC cycles, +11 % wall time on the six
trusted workloads (+8 % averaged over placements), twice the longest
pause and 4-8 KB of start memory; it completes dl90 sometimes, which the
C++ collector never does. With its minor path in IRAM it is at 1.07x the
GC cycles and +2-4 % wall, but it gives up 13 KB of heap (start memory 17-
22 KB below the default's). The gap sits in the multi-process workloads
(service20x2 2.5x the GC cycles in flash, 2.0x with IRAM; alloc20x3 1.5x
in flash, 0.86x with IRAM) and in the pause (every longest collection is
a compaction at a bound); the single heaps are near the C++ collector
(dl30 1.00x, dl60 0.75x in flash; alloc30 1.40x in flash, 0.78x with
IRAM).

**The three largest remaining items:**
1. *Full collections at a bound compact at twice a C++ mark-compact's
   cost* (77-96 % of A's full collections on this chip; the longest pause).
   Either proof work on the full collection's speed (configuration C's
   features are proved; they need the collections that run off the
   scheduler threads moved, a C++ change, about a week, STACK-DEPTH.md) or
   a review of "a bound compacts" for trusted heaps (sweep below the growth
   mark, compact at a refusal: policy + review + the model-checker jobs of
   the sweep decision, about a week; at most about -450 Mcyc, A to about
   1.04x, section 40, before the cost of the pages a sweep keeps).
   *Kind: proof or review/policy.*
2. *Memory the generational heaps hold in multi-process workloads*
   (whole-page promotion on 2-10-page heaps, the trusted room: the system
   heap refuses young pages, and refusals and limits make 9x the C++'s
   full collections in service20x2). Policy inside the rules does not move
   it (section 40). Sub-page promotion (survivors into the last old page's
   tail, or aging that keeps more than one page young) is a change of T2's
   texts and the minor collection's proof. *Kind: proof (texts changed);
   weeks.*
3. *The collector's code in flash, and the placement of the program
   images.* The minor path in IRAM takes 18 % off A's GC cycles and 6 %
   off its wall time but costs 13 KB of heap; IRAM that is not heap (the
   Bluetooth controller's 21.9 KB in firmware without BLE, the core's IRAM
   functions by their time share) is a linker/configuration question
   (days). The firmware tool's placement of the program images moves every
   firmware's wall time by up to 12 %, the default's included: fixing their
   offset modulo 16 KB (`tools/firmware.toit`, chosen with the hot-list
   method) is tooling work of a few days, for the main line. *Kind:
   linker/tooling.* (The NSAU lowering, section 34, stays small: compiler.)

## 42. Changed glue, checks, boards, what remains

**Source change** (commit 219cf8729; every line under
`TOIT_SANDBOX_RUST_GC_EXPERIMENT`, inside `TOIT_SANDBOX_RUST_GC_GEN`; both
knobs default off, and the configuration A measured in section 41 has them
off). Functions whose text changed, for the model-checker jobs later (list
only; no harness was run or changed):
- `src/sandbox_gc.cc`: `TwoSpaceHeap::copying_allocate_slow` (knob P: the
  refused-page path may leave `rust_gen_full_next_` clear when it was clear
  and the young space has pages), `TwoSpaceHeap::collect` (knob L/M: a
  minor collection at the limit while the old space fits it), and new:
  `rust_gen_page_minor`, `rust_gen_limit_minor`.
No proof, statement, PROPOSED text, harness or trusted text changed; the
rules used: E6 (P leaves the flag set whenever a tail was reopened), the
GC-and-retry protocol (a minor collection only as a first attempt; every
refusal still follows the try-hard compaction).

**Measurement only, never committed**: `scripts/why.patch` (the reason
counters), `fw.sh`'s `PAD`/`RPAD` (build copies only), the `TOIT_HW_PERF`
firmware (an existing Kconfig option, set in measurement builds only).
`git diff fedc199bb -- src` holds no `wall_` line.

**Checks.**
- Default device build unchanged: the default classic-ESP32 firmware
  (`f2`) at this branch's head against fedc199bb (`scripts/build-default.sh`,
  `scripts/cmp-loaded.sh f2base f2`): **17 loaded sections identical**
  (`logs/cmp-loaded.log`). The default device staticlib
  (`gc-generational/cmpcode.sh`, xtensa-esp32 and thumbv7m): identical after
  normalization (`logs/cmpcode.log`; nothing under `verified/` but this file
  changed).
- Hosts: the knobs are under `TOIT_SANDBOX_RUST_GC_EXPERIMENT`, which only
  embedded builds define; the hosts' preprocessed text is the base's.
- Device runs: every boot ran its list to the end: no panic, reset, Guru
  Meditation, FATAL or verifier failure (the `faults` column of
  `logs/chain-*.out`); out of memory (exit 1) only dl90, as in the tables.

**Boards and coordination.** e1, e2 (classic ESP32) and the C6
`...5959032636` under the shared lease (`~/tmp/esp32-use`, owner agent2;
one claim per capture, heartbeat renewals every 2 minutes, released at the
capture's end) with the lines in `~/tmp/esp32-use2.txt`; the other agent's
file showed no use during this stage (its last line: finished using e2 at
09:40:56 UTC). Every flash after `guard.sh` (allow-list, chip type and
MAC), full erase, no WiFi, no BLE, no flash read or dump. Left erased:
e2 and the C6 at 15:00 UTC, e1 at 15:10 UTC; no lease held at the end. The
other C6, the H2 and the CH340 device were not touched.

**What remains.**
- The firmware tool's placement of the program images (section 37): a
  fixed offset modulo 16 KB for every firmware, chosen by measurement; a
  main-line tooling change, not made. Until then a wall-time comparison of
  two firmware on the classic ESP32 must equalize the image offset
  (`RPAD`) or average over several.
- The review of "a bound compacts" for trusted heaps (section 40), and the
  sub-page promotion question (section 41, item 2).
- Not separated: which placement makes the main line's option build
  `f2strg` 4 % slower than the default at the same image offset (section
  37).

# Stage 8: consolidation with the proof line (branch `gc/gen-consolidated-3`)

Branch `gc/gen-consolidated-3` from the proof line `gc/gen-package`
(48f0565ef) with `gc/esp32-wall` (d08905b2b) merged; a SIDE branch,
everything trusted stayed PROPOSED (in force since 2026-12-19). Durable
copy and logs: `opentoit-sandbox-artifacts/gen-consolidated-3/`. No board was run.

## 43. What changed under the device experiments [code]

**The aging glue is the proof line's.** An aging minor collection
(`TwoSpaceHeap::rust_gen_age`, SMALLHEAPS.md section 5) clears no card
byte and gathers no slot: `rust_gen_age_cards` and the heap's slot buffer
(`rust_gen_slots_`) are gone. Dropped from this line with them:
- the experiment's table sizing without the slot buffer's words (section
  27, "T2, the slot buffer's words"; `sroom`): there is no separate slot
  buffer any more, so the tables hold the `room` words once, with or
  without aging (the memory of the cut, without the cut);
- the gathered-slot count of `device_gc_info_[4]` (the fifth sum of the
  `GCMINOR` line): always 0 now;
- the slot buffer in `rust_gen_drop_tables` (knob t/T: the tables only)
  and in `device_gc_table_bytes`.
The `DEVICE_PH_PAGES` tick stays before the aging step, so the *pages*
phase of an aging collection is `rust_gen_age` (list rebuild, frees, window)
instead of the card pass plus the list rebuild.

**The tail reopening of section 28 is common code.** The reopening when the
system heap (or the page pool) refuses the fresh page is no longer under
`TOIT_SANDBOX_RUST_GC_EXPERIMENT`: it is the generations' glue for hosts and
devices (the hosts had the same defect), model-checked by
`heap-quota-rust-gen-grow` with three mutants
(`verified/cxx/annotated/run.sh`). The experimental device builds behave as
before (they had the fix since cadce845f); the default device build has no
generations and is unchanged.

## 44. What of this document's numbers is no longer exactly the code [inferred]

- **Every configuration with aging** (`a25`/`a50`: `x-mea`, `msa`,
  `minora`, the `me-y*a*` and `ms-y*a*` sweeps of section 4, `me-y0a25`,
  A, B, C and their IRAM, cut and policy variants in sections 13-16, 19-25,
  26-30, 32-35 and 37-41): the aging step no longer clears the old pages'
  cards (before: every old page's but those holding a gathered slot into the
  kept page). The old cards stay dirty until the next promoting minor
  collection clears them, so the minor collections after an aging one scan
  more dirty cards (*gather* longer) and the aging collection's *pages*
  phase is shorter; the GC cycles, the minor/full mix and the pause of these
  configurations may move. Memory is about the same as with section 27's
  cut (the slot buffer's words once, inside the tables).
- **Configurations without aging** (`gen`, `comp`, `minor`, `ms`, `me`,
  `x-me`, `f2*`): the minor glue they run is the same as before apart from
  the slot buffer that only aging used; their numbers stand.
- The `GCMINOR` gathered-slot sums (sections 12, 14) are not produced any
  more (0).
- `STACK-DEPTH.md`: `rust_gen_age_cards` had a 64-word array on its frame,
  called after the Rust entry returned (not on the deepest path); the
  depths there stay upper bounds [inferred; not re-measured].

**To re-measure on boards** (when boards are free): on the classic ESP32,
A (`me-y0a25+ms.fs.pd`, the sections 41-42 configuration, with and without
`irh`) and C (`me-y0a25+all6.m512`) on the gendrv workloads, the soaks of
section 28/29 (the restart's fix is the same code), and the per-phase cycles
of an aging minor collection (section 32); on the C6, `me-y0a25`, A and B
(sections 4 and 16). The non-aging configurations need no re-run.

# Stage 10: collections handed to a scheduler thread, and the 512-entry mark stack (branch `gc/off-thread`)

Branch `gc/off-thread` (from `gc/consolidated-slow` d47f4ebe4, merged with
`wip/collector-proofs` 639d8c5e5: `ExternalThreadScope`). Stage 9
(sections 45-51) is on `gc/consolidated-device`; its numbers are cited
from there. Measurement firmware from the local branch
`gc/off-thread-measure` = this branch + the two image-placement commits of
`fix/image-cache-offset` (as stage 9: 56c634f3d, 94851b597; every program
image at 5 KB within the classic ESP32's 16 KB cache way). A SIDE branch;
every trusted text stays PROPOSED. Durable copy, scripts, logs:
`opentoit-sandbox-artifacts/gc-gen-device/off-thread/` (`DESIGN.md`: the
hand-off's design, deadlock analysis and proof plans). The firmware
were built from `gc/off-thread-measure`, where the code commits have other
hashes: 9cd7cd268 = a38eadd3a here (the fixture), 9ed46a863 = e6bb5f500
(the wait for a collection under way).

## 52. The hand-off [code]

Common code, every collector: `Scheduler::gc_on_scheduler_thread()`
(src/scheduler.{h,cc}). A thread that is not a scheduler thread posts a
request, wakes the idle scheduler threads and preempts the processes the
busy ones run, and waits; a scheduler thread's loop (`Scheduler::run`,
between two processes) runs the same `gc(null, malloc_failed=true,
try_hard=true)` the requester ran before (`serve_gc_request`, one at a
time; tickets: a collection that starts after a request serves it). The
wait is bounded: no scheduler thread took the request within 1 s, or it is
not finished within 3 s: the call returns false and the caller's retry of
its allocation fails (null, as mbedTLS's own calloc; the BLE callbacks'
`kBleMallocFailed` paths; NULL / `TOIT_ERR_OOM` from the C API). On a
scheduler thread, before the first one runs and at exit: in place, as
before. Callers moved: `BleCallbackScope::gc` (NimBLE host), the mbedTLS
hook `tagging_mbedtls_calloc` on a VM thread (TLS thread; NimBLE host under
LE-SC pairing), `toit_gc` and through it the C API's allocation wrappers
and OOM retries (a task of an external component). Not moved: `toit_gc`
when `OS::prepare_timed_wait()` cannot allocate the wait resources (no
bounded wait possible: it collects the idle processes in place, as
before); the hook on a task without a Toit `Thread` (never collected).
Semantic change, one: if every scheduler thread is blocked on a lock the
requester holds (a BLE primitive waiting for the BLE lock that the
callback holds; the C6 has one scheduler thread), the request is not taken
and the allocation fails after 1 s, where the in-place collection
collected the other processes after its 1 s preemption wait. Deadlock
free: the collection takes no lock a requester can hold (levels 0-1: the
BLE group mutex, the TLS mutex; the collector takes the scheduler (2) and
heap (6) locks), and every wait is bounded. Details: `DESIGN.md`.

Tests: host ctests (default build) external/messaging/RPC/TLS 49/49, the
foreign-thread ctest 30/30 and a new one,
`tests/ctest/external-gc-hand-off-toit-run-test.c` (four foreign threads
call `toit_gc` and `toit_malloc` 20 times each, at once, while the Toit
process is idle or busy; a call that is not served within 1 s fails the
test), 25/25; in `build/host-all` with `rust-minor-evacuate-all` and
`TOIT_SANDBOX_GC_VERIFY=1`: the sandbox ctests 215/216 (the one failure
`cli/large-array-chain-snapshot`'s 120 s timeout, also alone, at a load
average of 94 on the machine; it does not use the C API or the threads
changed here), external/messaging/RPC/TLS 50/50, the hand-off and
foreign-thread ctests 20/20 each.

## 53. Firmware, method, mishaps [done]

`scripts/build-s10.sh`, `build-s10c.sh` (one build tree per target,
deleted after the target). Configurations (the knob strings of stage 9):
default `f2st`; A = `x-me-y0a25+ms.fs.pd@ysTkuF`; **A512** = A +
`mark-stack-512`; **C** = A + `page-guess` + `page-shift` + `page-bracket`
+ `mark-stack-512`. Every firmware has the hand-off; `nh-` = MEASUREMENT
ONLY `scripts/nh.patch` (no hand-off: the code before this stage). Stack
firmware: `stk-` / `stknh-` (`scripts/stk.patch`, `stknh.patch`; no
statistics, `xn-`). Method as stage 9: gendrv (six trusted workloads, dl90,
the sandboxed gcload workloads), 3 runs per firmware and board (the first
after a full erase and flash), classic ESP32 e1 and e2, C6
`...5959032636` (`gendrv-c6`, ballast to 128 KB free); stack runs on e1,
e2 and the C6 USB-JTAG board (`stkdrv`: gendrv + a passive BLE scan loop
whose callbacks force a collection at most every 400 ms, + the `gcstk`
task calling `toit_gc()` from a plain FreeRTOS task every 1.5 s).

Mishaps (no board harm; logs in `logs/discarded/` with a README): (1) the
first "no hand-off" patch was broken (a perl substitution inserted a dead
global instead of changing the line): those `noho-`/`stknoho-` firmware had
the hand-off; rebuilt as `nh-`/`stknh-`, every number here is from the
fixed ones. (2) A `cmake .` in `build/host` replaced the SDK's pinned
version string; envelopes made meanwhile were rejected by the firmware
tool (A512 rebuilt; `scripts/sdkpin.sh`). (3) The C6 stack firmware of
the proved configurations do not fit the C6's default app partition with
the driver (1,902,976 > 1,900,544 B): run with the test partitions
(`TESTPARTS=1`); a run after the failed flash ran the previous firmware
and was discarded (`run-gen2.sh` now stops after a failed flash).

## 54. Stacks before and after [measured]

STACK-DEPTH.md section 8 (the table; `logs/measured-*.md`). In short,
least free stack of the 4 KB NimBLE host task with BLE callbacks that
collect: classic ESP32 C++ 1,760-1,792 -> **2,768**, A 1,168-1,216 ->
**2,768**, A512 / C (in place: overflow, section 7) -> **2,768**; C6 C++
2,464 -> 3,071, A 1,856 -> 3,071. The foreign task (`gcstk`): 1,488-2,176
bytes of collection -> 558. The scheduler threads: unchanged by the
hand-off (C++ 4.6 KB, A 3.9-4.0 KB free); with the 512-entry mark stack
1,920-2,192 bytes free on the classic ESP32, 2,672-2,784 on the C6.

## 55. The mark stack: 512 entries, in `trace_ip`'s frame [measured, decided]

With every collection on a scheduler thread (8,192 bytes), the 512-entry
mark stack (crate feature `mark-stack-512`, 2.2 KB in `trace_ip`'s frame)
only has to fit there. **Rule** applied, per thread that collects: (i)
static margin = stack - (deepest caller measured at the collection's entry
+ static collection depth + an interrupt frame) >= 1 KB, and (ii) measured
least free stack over the runs and a 15-minute soak >= 1.5 KB. Scheduler
threads with A512:

| | callers (measured) | static collection (`Scheduler::gc`, scripts/analyze.sh) | interrupt frame | margin (i) | least free measured (ii) |
|---|---:|---:|---:|---:|---:|
| classic ESP32 | 2,112 | 4,032 | 250 | **1,798** | **1,920** (soak 1,920-2,192) |
| C6 | 1,760 (stage 3) | 3,824 (C, stage 3) | 160 | **2,448** | **2,672** |

Both hold, on both chips, so the frame version stays: no new input of
the proved entry. The alternative, a mark stack outside the frame (a
buffer the glue supplies: a static one per scheduler thread, or in the
heap's tables), would be a trusted-text change: the entry's requires gain
"a mark-stack buffer of N entries, exclusively owned by the call, distinct
from every heap page, root slot and table word", and the exclusivity
obligation (verified/gc/TRUSTED.md) one buffer per thread that can
collect at the same time (two scheduler threads on the ESP32); it would
cost 2 KB of RAM per scheduler thread (4 KB on the ESP32) permanently or
2 KB per heap, against stack that is already allocated. Not needed.
Remaining risk outside the rule: an external service's callback (it runs
on a scheduler thread) that calls `toit_malloc` deep in its own code: its
collection runs at that depth (include/toit/toit.h says so); not measured
(no such service in the firmware).

Verified: `verified/gc/check.sh` has the configuration A512 (crate
features `mark-stack-512`, `fused-slide`, `mark-scan`, `page-bounds`) as
`gc-a512` / `gc32-a512`: 989 verified, 0 errors, 64- and 32-bit words
(`logs/gc-check-verus.log`; the other six configurations unchanged: 982 /
989 / 989 each).

## 56. Classic ESP32: the configurations against the default firmware [measured]

Medians of 3 runs per board (e1 / e2); x = against `nh-f2st` (the default
firmware without the hand-off: the code before this stage); wall: the six
trusted workloads; `logs/tables-s10.md`:

| | `nh-f2st` (default) | `f2st` (default + hand-off) | `nh-A` (A, stage 9) | A + hand-off | **A512** + hand-off | C + hand-off |
|---|---|---|---|---|---|---|
| GC Mcyc, six trusted (x) | 1,580 / 1,572 | 1,533 / 1,529 (0.97) | 1,836 / 1,884 (1.16 / 1.20) | 1,758 / 1,793 (1.11 / 1.14) | **1,714 / 1,725 (1.09 / 1.10)** | 1,807 / 1,803 (1.14 / 1.15) |
| GC Mcyc gc-strings / gc-worker | 39 / 425 | 38 / 424 | 59 / 610 | 61 / 580 | 55 / 613 | 52 / 621 |
| wall s (x) | 45.54 / 45.52 | 46.48 / 46.53 (+2.1 %) | 49.70 / 49.97 (+9.4 %) | 50.59 / 50.80 (+11.3 %) | 50.26 / 50.27 (+10.4 %) | 49.29 / 49.25 (+8.2 %) |
| longest collection ms (six / all) | 12.3 / 16.6 | 12.3 / 16.5 | 23.3 / 31.4 | 23.1 / 31.6 | **18.6 / 25.3** | 19.9 / 27.2 |
| free at the driver's start KB | 107.9-108.0 | 107.9-108.0 | 99.6-103.6 | 91.3-107.7 | 99.6-103.6 | 99.6-103.6 |
| least free at a collection KB | 3.7 / 4.1 | 3.4 / 5.9 | 2.3 / 2.6 | 1.6 / 2.5 | 1.5 / 2.6 | 2.5 / 2.3 |
| sum of peaks KB | 428 | 424-428 | 588-592 | 592-596 | 584-588 | 584-588 |
| dl90 completed (of 6) | 0 | 0 | 6 | 6 | 6 | 6 |
| toit.bin B | 1,467,296 | 1,467,504 (+208) | 1,499,200 | 1,499,408 | 1,499,648 | 1,500,176 |

Per workload (e1, x `nh-f2st`): A512 dl30 0.68, dl60 0.61, alloc30 1.15,
steady40 1.42, alloc20x3 1.26, service20x2 2.34; A + hand-off 0.78, 0.68,
1.22, 1.18, 1.14, 2.46.

Reading:
- **The hand-off costs nothing measurable here**: gendrv never collects
  off a scheduler thread; `f2st` against `nh-f2st` and A against `nh-A`
  differ by -3..-5 % GC cycles and +1.7..+2.1 % wall time with the same
  collection paths: the flash layout of 208 bytes more code (stage 7: the
  same firmware varies by up to 12 % with its layout). The wall times
  below are therefore +-2 % layout.
- **The 512-entry mark stack** (A512 against A, both with the hand-off):
  GC cycles -2.5..-4 %, the longest collection -20 % (31.6 -> 25.3 ms;
  1.52x the default's 16.6 instead of 1.9x), dl30/dl60 -10..-13 %; nothing
  worse. **The page features add nothing** (C against A512: +4..+5 % GC
  cycles, longest +1.9 ms; wall -2 %, inside the layout noise).
- **Standing on the product target (A512 with the hand-off)**: 1.09-1.10x
  the default firmware's GC cycles (stage 9's A: 1.16x), wall +10.4 %
  (stage 9's A: +12.5 %), longest collection 1.52x (stage 9: 1.9x), 4-8 KB
  less free at the driver's start, the same as stage 9's A; dl90 completes
  in every run (the default: never). The remaining GC gap is
  service20x2 (2.3x: its compactions at the bound, stage 7), alloc20x3,
  steady40, alloc30 and the sandboxed gcload heaps (1.15-1.45x).

## 57. ESP32-C6 [measured]

C6 `...5959032636`, `gendrv-c6` (ballast to 128 KB free), 3 runs each,
160 MHz:

| | `nh-f2st` | `f2st` | `nh-A` | A + hand-off | **A512** + hand-off | C + hand-off |
|---|---|---|---|---|---|---|
| GC Mcyc, six trusted (x) | 859 | 858 (1.00) | 793 (0.92) | 807 (0.94) | **715 (0.83)** | 737 (0.86) |
| wall s | 45.21 | 45.22 | 47.61 (+5.3 %) | 46.95 (+3.8 %) | 46.60 (+3.1 %) | 46.62 (+3.1 %) |
| longest ms (six / all) | 14.7 / 20.8 | 14.7 / 20.8 | 25.2 / 35.0 | 25.1 / 35.7 | **19.7 / 27.1** | 20.7 / 28.7 |
| sum of peaks KB | 428 | 424 | 612 | 624 | 612 | 608 |
| toit.bin B | 1,598,864 | 1,599,104 | 1,629,952 | 1,630,192 | 1,630,368 | 1,630,912 |

A512: -11 % GC cycles against A, longest -24 %; C again no better than
A512. (Stage 9's C6 A: 0.84x the default; the default firmware here runs
45.2 s against stage 9's 46.1.)

## 58. Soaks and the foreign-task probe [measured]

**gendrv soak** (15 minutes, e1, A512 with the hand-off, as stage 9's):
13 rounds, 126 workloads, none failed but dl90 (out of memory in 13
rounds), no restart, panic or fault; GC 42,378 Mcyc, longest collection
29.0 ms, least free memory at a collection 1.8 KB (largest block 0.5 KB),
free after a round 106 -> 81 KB. Stage 9's A: 13 rounds, 41,517 Mcyc,
30.7 ms, 1.3 / 0.5 KB, 106 -> 81 KB: the same.

**BLE soaks** (15 minutes, `stkdrv-*-soak.toit`: the gendrv soak plus the
passive scan loop, its callbacks forced to collect at most every 400 ms,
and the gcstk task; stack firmware without statistics). With BLE running
the driver starts with 65-74 KB free (classic ESP32; without BLE 100-104),
so the workloads run near the end of memory:

| board, firmware | boots | rounds | workloads failed (not dl90) | system-process OOM restarts | "Potential dead-lock" FATAL | hand-offs served / given up / longest wait |
|---|---:|---:|---:|---:|---:|---|
| e2, A in place (`stknh`) | 2 | 16 | 25 | 1 | 0 | - |
| e1, A hand-off (before e6bb5f500) | 2 | 10 | 17 | 1 | **1** | (no counters) |
| e2, A512 hand-off (before e6bb5f500) | 1 | 7 | 12 | 0 | **1** | 1,568 / 0 / 2.0 s |
| e2, A512 hand-off (`stk2`, e6bb5f500) | 3 | 17 | 29 | 2 | 0 | 2,736 / 0 / 1.04 s |
| C6, C hand-off (before e6bb5f500) | 1 | 13 | 0 | 0 | 0 | 986 / **4** / 0.43 s |
| e1, default C++ hand-off / e2, in place | 3 / 3 | 22 / 26 | 45 / 80 | 2 / 2 | 0 / 0 | (no counters) |

The FATAL is the scheduler's watchdog (`Scheduler::tick`): a process (the
driver, which runs the BLE scan primitives) made no progress for 10 s. Its
cause, found from these runs: a callback holds the BLE lock while it waits
for the hand-off; when a collection of every process was already under way,
the first version waited for that one AND a new one, each waiting up to
1 s for the driver, which is blocked on the BLE lock (longest wait 2.0 s);
with callbacks forced back to back the NimBLE task held the lock most of
the time and the driver starved. The in-place collection returned at once
in that case (it finds the barrier taken). Since e6bb5f500 the requester
waits for the collection under way (longest wait 1.04 s): no FATAL in its
17 rounds, the same out-of-memory restarts of the system process as the
in-place control (the regime's: BLE and the workloads exhaust the memory).
The forced collections are a stress of the measurement (a real callback
collects only when its allocation fails). The C6 soak (one scheduler
thread) gave up 4 of 986 requests: no thread could take them within 1 s
(the case of section 52 where the only scheduler thread waits for the BLE
lock); no fault.

**Foreign-task probe** (gc-foreign-thread's external service whose own
FreeRTOS task, 6 KB stack, calls `toit_gc`, the allocation wrappers and
`toit_msg_notify` in a loop; configuration C; e1/e2; `ftdrv`: 20 s idle,
then 180 s with churn; `ftretry`: an allocation that only fits after the
collection):

| | stack used of 6,144 B | idle process collected in 20 s | ftdrv: stalls / notify errors | ftretry |
|---|---:|---:|---|---|
| C in place (`ftnh`) | 4,320 | 90 | 0 / 0 (828 loops) | 5/5 ok |
| C hand-off (`ft2`) | **1,920** | 90 | 0 / 0 (828 loops) | 5/5 ok |

(The probe's oversized retry allocation, largest block + 256 bytes, meant
to stay unsatisfiable, succeeded 72 times in place and never with the
hand-off: the collection's timing against the probe's allocations differs;
the guaranteed case, ftretry, succeeds 5/5 in both.)

## 59. Proof and trust status, checks [checked]

**Trusted texts: unchanged.** The collection a scheduler thread runs for a
requester is `Scheduler::gc(null, true, true)`, the call the requester ran
before; its targets are the processes `claim_gc_target` suspended
(SUSPENDED_IDLE / SUSPENDED_SCHEDULED, or SUSPENDED_AWAITING_GC under the
cross-process barrier), each collected under its heap's lock
(`ObjectHeap::gc`): the case "a target the scheduler suspended" of
verified/gc/TRUSTED.md's exclusivity obligation and of CONTRACTS.toml's
"under the heap's lock with the process not running". Neither text names
the OS thread; the requester touches no heap while it waits. The proved
entries' inputs are unchanged (the mark stack stays in the frame, section
55). Who holds what when a scheduler thread collects for a foreign
requester: the scheduler thread holds the scheduler lock only around
target selection and resumption, each heap's lock during its collection
(as before); the requester holds its own locks (BLE group, TLS mutex,
NimBLE's, an external component's) and none of the VM's while it waits.

**Model-checker harnesses.** Jobs that extract a function this branch
changed (`verified/cxx/annotated/run.sh`, awk extractions): only
`scheduler-worker-handoff` (it extracts `Scheduler::run`, which now
serves requests). Its fixture started with an arbitrary Scheduler, so the
new branch ran on a nondeterministic `gc_request_pending_` and the job
FAILED ("one worker takes the dispatch lock before selecting work",
`logs/mc-scheduler-worker-handoff-before-fixture.log`). Fixture change
(a38eadd3a): the scheduler starts with no request pending or served; the
branch itself is not modelled there (proof plan 3 below). Then: LP64,
ILP32, ILP32-abi, ILP32-esp32 ok (793 properties each), and its 9 mutants
each caught (`logs/mc-scheduler-worker-handoff.log`). `Scheduler::gc`,
`toit_gc`, the BLE scope and the mbedTLS hook are extracted by no job.
Jobs that include src/scheduler.h (the class gained five fields) without
extracting a changed function, fast tier run with `--quick`:
scheduler-gc-scan (4 ABIs + its mutants) ok; scheduler-gc-ownership,
scheduler-notify, scheduler-target-queue: see section 60. Slow tier not
run (none of its jobs extracts a changed function).

**Other checks.** `render.sh --check`: rc 0, every rendering ok
(`logs/render-check.log`). Verification epoch
(`cmake -DMODE=check -P verified/verification-epoch.cmake`): "1a26eb71:
recorded": no watched input changed (src/scheduler.h is a reviewed
non-input; the other changed files are not in the closure); not updated.
`verified/gc/check.sh --only verus,verus32`: all eight configurations
0 errors (section 55). `verified/check.sh` / `gate.sh`: no new section.

**Unproved, with a plan each** (C++ outside the proved collector):
1. *The hand-off protocol* (`gc_on_scheduler_thread`, `serve_gc_request`,
   the loop's branch): every requester returns within 3 s; it returns true
   only after a collection that started after its request (or the one
   under way when it asked) finished; at most one requested collection at
   a time; a request is withdrawn with its last waiter; the five fields
   only under the scheduler lock. Plan: a CBMC harness in the style of
   `scheduler_worker_handoff.cc` that extracts the two functions and the
   loop by awk and runs two requesters and two scheduler threads as
   nondeterministic interleavings of their lock-protected steps (each
   critical section one step; the clock a nondeterministic monotonic
   value; `OS::wait_us` returns at any time not after its deadline),
   asserting the claims with 3 loop turns per thread, plus one mutant per
   claim (no waiter count, serving while serving, ticket = started). About
   a day.
2. *No lock of a requester in the collection* (the deadlock argument): no
   `Locker` reachable from `Scheduler::gc` takes the BLE group mutex, the
   TLS mutex or a resource-group mutex. Plan: from the stack study's call
   graph (`scripts/static-callgraph.awk`, `static-gc.rules`) list every
   `Locker` constructed below `Scheduler::gc` with its mutex and level,
   and check the list against an allow-list (scheduler, heap, spare chunk,
   process mutexes) in a script; function pointers outside the rules stay
   a reviewed assumption. Half a day.
3. *The loop's new branch in the worker hand-off fixture*: a second
   fixture with `gc_request_pending_` nondeterministic that checks the
   branch returns to the loop under the lock with the counters advanced,
   the ready queue untouched and one watchdog feed per turn. Half a day.


## 60. Changed files, boards, what remains

**Changes on `gc/off-thread`** (after the merge of `wip/collector-proofs`):
src/scheduler.{h,cc} (`gc_on_scheduler_thread`, `serve_gc_request`, the
run loop's branch, five fields; 1bdcbbe44, e6bb5f500),
src/resources/ble_esp32.cc (`BleCallbackScope::gc`), src/resources/tls.cc
(the mbedTLS hook), src/messaging.cc (`toit_gc`), include/toit/toit.h (the
C API's thread note); tests/ctest/external-gc-hand-off-toit-run-{test.c,
input.toit} (new); verified/cxx/harness/scheduler_worker_handoff.cc (the
fixture, a38eadd3a); verified/gc/check.sh (configuration A512); this
document and STACK-DEPTH.md. `src/sandbox_gc.cc`: NOT changed. No proof,
theorem, assumption or trusted text changed.

**The default collector, BLE soak** (the control for section 58): default
C++ with the hand-off (e1): 3 boots, 22 rounds, 45 workloads failed
(dl90 25 times), 2 system-process out-of-memory restarts, no FATAL; in place (e2): 3 boots, 26 rounds,
80 workloads failed (dl90 29 times), 2 system-process restarts, no FATAL.
Both restart the system process out of memory like the proved
configurations: the BLE soak's
memory regime, not the collector's or the hand-off's.

**Boards and coordination.** Classic ESP32 e1 and e2, the C6
`...5959032636` (gendrv) and the C6 USB-JTAG board (stack runs), each
capture under an `~/tmp/esp32-use` lease as owner `agent2-offthread`
(claimed per capture, renewed every 2 minutes by the heartbeat, released
at its end; no renewal failed), with the started / still / finished lines
in `~/tmp/esp32-use2.txt` (shared with the other agent2, owner
`agent2-boundrule`, which ran on the same boards today; its lines are its
own). `guard.sh` (allow-list, chip type, MAC) before every flash; full
erase before every flash; no WiFi, BLE passive scan only (no connection,
no pairing, no advertising); no flash read or dump. The ESP32-H2, the
CH340 device and the FTDI probe were not touched. The other agent's file
(`esp32-use1.txt`) showed no use of these boards today. Lease contention:
the other agent re-claims a board within a second of releasing it; the
first chains (30 s polling, and waiting while the pair board was held)
waited 20-40 minutes; `devuse2.sh` / `devuse3.sh` poll every second and do
not wait for a pair board that agent2-boundrule leases itself. Every
board left erased (erase-flash, no read): the USB-JTAG C6 at 11:09, the C6
`...5959032636` at 11:26, e1 at 13:03, e2 at 13:21 UTC; no lease held at
the end.

**What remains.**
- The proof plans of section 59 (hand-off protocol, lock reachability,
  the loop's branch in the worker fixture): about two days.
- The NimBLE pairing and TLS paths are static only (no WiFi, no pairing).
- The blocked case: when every scheduler thread waits for a lock the
  requester holds (the C6: 4 of 986 forced requests in 15 minutes), the
  allocation fails after 1 s where the in-place collection collected the
  other processes. A BLE callback could release the BLE lock while it
  waits only if the callbacks re-checked their resources after the wait
  (a resource can be closed meanwhile): not done.
- An external service's callback on a scheduler thread that calls
  `toit_malloc` deep in its own code collects at that depth (up to about
  4 KB with A512); `toit_gc` without timed-wait memory collects in place.
- The proved collector as the default (the owner's goal): A512 with the
  hand-off is at 1.09-1.10x the default firmware's GC cycles, +10.4 % wall
  time and 1.52x the longest pause on the classic ESP32 (C6: 0.83x,
  +3.1 %, 1.30x). The gap is the compactions at the bound in the
  multi-process workloads (service20x2 2.3x; the bound rule, another
  branch), the minor path's flash stalls (stage 6: in IRAM 0.95x but
  12.4 KB less heap) and the sandboxed gcload heaps (1.4x).
- The BLE soak exhausts the classic ESP32's memory with every collector
  (system-process restarts): BLE takes about 30 KB; not a collector
  question, but a 15-minute soak with BLE and the gendrv list is not a
  clean pass/fail test there.

# Stage 11: the bound rule (branch `gc/bound-rule`)

Branch `gc/bound-rule` from `gc/consolidated-slow` (d47f4ebe4). Stage 9
(sections 45-51, the consolidated code on boards with the fixed image
placement) is on `gc/consolidated-device` and in
`opentoit-sandbox-artifacts/gc-gen-device/consolidated/`. Stage 10 was
developed in parallel on `gc/off-thread`; on `gc/device-combined` both are
merged and this stage's sections (52-59 on `gc/bound-rule`) are numbered
61-68. Goal (owner, 2026-12-19): the proved collector becomes the
default collector; close the gap to the C++ collector on the classic ESP32.
This stage changes the reviewed rule "a collection at a bound compacts"
(stage 7's largest item, section 41 item 1) for trusted heaps, in common
code (hosts and devices), with model-checker properties and mutants;
measures it on the classic boards; and re-evaluates sub-page promotion.
Durable copy, scripts and logs:
`opentoit-sandbox-artifacts/gc-gen-device/bound-rule/` (`README.md`, and
`POLICY-TEXT-CHANGE.md`: the old and new policy wording for the review).

## 61. What "a bound compacts" protects, per trigger [analysed]

The guarantees, and what carries each (POLICY-TEXT-CHANGE.md section 1 has
the long form):
- **G1, per heap, "no refusal that compaction would have avoided"**: every
  refusal follows the GC-and-retry loops' second attempt, which tries hard,
  and `rust_sweep_decide(true, ...)` compacts. Carried by the try-hard rule
  alone (the first sweep review's F4; SWEEP.md 6.1 calls every other
  compaction rule an optimization).
- **G2, across processes, "memory goes back when another process needs
  it"**: whoever needs memory asks for a collection of the others (a sandbox
  refused at the floor: `rust_gc_cross_due`, a cross-process collection
  that tries hard; a sandbox start short of memory: `CROSS_PROCESS_GC`, the
  retry tries hard; any process's second attempt; an idle-process
  collection after a refused malloc), and a heap collected for another
  process compacts (`SWEEP_OTHER`). Carried by `SWEEP_OTHER` and try-hard.
  The growth-mark rule added a proactive part ("near the floor no new
  fillers"), which matters only for a heap no such collection reaches.
- **G3, the quota and floor invariants** (`heap_quota.h` (A)-(D),
  `heap_quota_rust.cc` (E), the quota bound of docs/sandbox-guarantee.md):
  accounting that holds for every kind of collection (H-GC-R and its
  evacuating variant; target pages admitted page by page, (E0)). No
  compaction rule carries them.
- **G4, the sandboxed heaps' refusal step** (the refusal tests' tolerance):
  carried by G1; the quota and floor compactions make the first attempt end
  where compaction ends.

| trigger | protects | a sweep gives it? | an evacuation? | stage 11 |
|---|---|---|---|---|
| try-hard | G1 | no | no | compacts |
| collected for another process | G2 | no (compaction returns the most) | no (takes pages) | compacts |
| the heap's own limit | nothing (never a bound) | yes | when the margin allows | waste/evacuation rules, as before |
| the quota | G4 (attempt 1 as compaction's) | G1 yes (attempt 2 compacts) | no room | compacts, every heap |
| the floor (sandboxed heaps only) | G4, G2 | - | - | compacts |
| the system refused an external allocation | the requester needs system bytes now | G1 yes; kept | no | compacts |
| below the growth mark, sandboxed heap | G4, G2 | - | - | compacts |
| below the growth mark, **trusted** heap | G2's proactive part | yes: the sandboxes that need pages ask and get compactions; a sweep returns every empty page | none possible: `rust_evac_room`'s margin (growth mark + start bytes) is 0 there | **no bound** (rule 1): the waste rule decides |
| a refused page, sandboxed heap | G4 | - | - | compacts |
| a refused page, **trusted** heap | the heap's own allocation (attempt 1; the full collection owed after a reopened tail) | G1 yes: an emptied page is kept as the spare page and the retry allocates there; else the retry is refused again and attempt 2 compacts (the price: an escalation, section 63) | **no**: it would ask the system for target pages right after it refused one (review-consolidated-3 F4) | compacts under the default rule 1; **no bound** under rule 2 (measured, section 63: no gain, more escalations), never an evacuation |

**The rule** (`rust_sweep_bound_rule`, `TOIT_SANDBOX_GC_BOUND_RULE`, default
1, chosen by the measurements of section 63): for a trusted heap's full collection that neither tries hard nor is
made for another process, 0 = every bound compacts (the rule before), 1 =
the system below the growth mark is no bound, 2 = a refused page is no
bound either. After a refused page no evacuation is chosen under any
value, forced or not. Sandboxed heaps
(and a heap without a process) keep rule 0 whatever the knob says. Not
implemented: a follow-up compaction inside the collection when a sweep at
a refused page frees no page; the retry's try-hard attempt is that check
(section 63 measures how often it runs).

## 62. Implementation and checks [code, model-checked, tested]

**Code** (common code: hosts and devices, not under the experiment option):
`src/sandbox_gc.cc` `TwoSpaceHeap::rust_sweep_decide` (the rule; the
evacuation branch and the forced evacuation skip a refused page),
`rust_sweep_bound_rule` (new), `rust_sweep_count_relaxed` (new: counts and,
with `TOIT_SANDBOX_GC_SWEEP_TRACE=1`, traces `[rust-sweep-relaxed] mark|page
sweep|compact|evacuate`; the summary gets a `relaxed:` line),
`TwoSpaceHeap::collect` (one call to it); `two_space_heap.h`:
`rust_sweep_relaxed_`; comments at the two reopening sites of
`copying_allocate_slow`. The default device build (no proved collector) is
unaffected; the experimental device builds get the rule through the same
code (knob letters `0`/`1`/`2` of `fw-gen.sh`).

The old pages' tails as waste get a third value: `TOIT_SANDBOX_GC_WASTE_TAILS=2`
counts them for the system process's heap only (`rust_sweep_waste_tails_mode`,
`rust_sweep_tails_counted`; section 63 says why).

**Model checker** (ESBMC 8.6; the jobs' own `ACXX_WORK` under the
worktree's `build/`; fast tier only, the machine at load 80-110, so the
times are wall-clock inflated). `verified/cxx/harness/gc_rebuild.cc`: the
single policy property "a collection that tries hard, is for another
process or is at a bound compacts" is replaced by `check_bound_rule`, five
properties with the rule's value symbolic (0-2, fixed per run) and the
process kind any: (P1) "a collection that tries hard compacts" (G1's
carrier), (P2) "a collection for another process compacts" (G2), (P3) "a
trusted heap at a bound the bound rule keeps compacts", (P4) "a sandboxed
heap at a bound compacts" (G4: sandboxed heaps unchanged under every rule
value), (P5) "no evacuation right after a refused page"; checked after the
collection in the sweep jobs and in the evacuation jobs' `check_policy`
(the evacuation properties name the same kept bounds). Mutants
(`mc-mutants/gc-rebuild.sh`), each a minimal defect of `rust_sweep_decide`:
`-hard` (P1, existed), `-other` (P2, new), `-nopage` (the refused page no
bound under any rule: P3, existed, re-targeted), `-mark-rule` (rule 0 does
not keep the growth mark: P3, new), `-sandbox-rule` (the rule applied to
sandboxed heaps: P4, new), `-evac-nopage` (the evacuation branch without the
refused-page test: P5, new, slow tier: the evacuation jobs are all slow).
`verified/cxx/harness/sweep_tails.cc` (`gc-sweep-tails`, its stand-in
environment): the policy kind, the rule and whether the tails count are any
values; its two properties are unchanged.
**Verdicts** (fast tier, `run.sh gc-rebuild-sweep`, commit e425b506a; the
checked text of `rust_sweep_decide` is the same at the branch head: the
later changes are the rule's default, outside the extracted function, and a
line inside `#ifdef TOIT_SANDBOX_RUST_GC_GEN`, which these jobs do not
define; `logs/mc-gc-rebuild-sweep-fast.log`): `gc-rebuild-sweep/ILP32` **1643
properties passed**; its mutants each violate exactly their property:
`-hard` (P1), `-other` (P2), `-nopage` and `-mark-rule` (P3; `-nopage`
first violated P4 too and was rechecked without it), `-sandbox-rule` (P4),
and the unchanged `-window`, `-waste`, `-keep`, `-sentinel`, `-live`,
`-roots`: run.sh "failures: 0, no verdict: 0". `gc-sweep-tails` (both
widths, with its two mutants): both jobs pass (properties `tails_late`, `tails_only_more`; commit 83d34cd5a, with the tails mode 2), both mutants (`-small`, `-less`) violate their property at both widths (`logs/mc-gc-sweep-tails-fast.log`). Not run here (slow tier,
for the next slow run): `gc-rebuild-sweep/LP64`, `gc-rebuild-sweep-two`
(both widths), `-two-spare/ILP32`, `gc-rebuild-sweep-three` (both widths),
every `gc-rebuild-evac*` job and mutant, among them the new
`gc-rebuild-evac-nopage/ILP32` (P5). The mutant ledger
(`mutation-check.sh --record`) is not updated: `-hard` and `-nopage`
changed, `-other`, `-mark-rule`, `-sandbox-rule`, `-evac-nopage` are new.
Other checks: `counter-access-check.sh` ok (82 accesses, all listed),
`device-mc-check.sh` ok (with `mc-pitfall-check.sh` ok), `render.sh
--check` ok (86 renderings), the verification epoch unchanged
(`1a26eb71`, recorded).

**The retry loop is not model-checked.** No `heap-quota-rust-*` family runs
the three attempts: they check the accounting step of each entry point
(GROW, EXTERNAL, REFUND, LIMIT), and the collection by its contract H-GC-R.
"Every refusal follows a try-hard compaction" rests on (P1), model-checked,
and on the loops in `interpreter_v2.cc`, `interpreter.cc`,
`interpreter_run.cc` and `Scheduler::gc`, *reviewed* (as in SWEEP.md 6.1);
the refusal tests measure it (below).

**Host tests** (`build/host` with the proved collector's host options;
`opentoit-sandbox-artifacts/gc-gen-device/bound-rule/logs/ctest-*.log`).
- `tests/sandbox/rust-gc/sweep-test.toit`, new scenario *mark*: a trusted
  heap with the simulated system heap below the growth mark from the start;
  rule 0: 0 sweeps, 76 compactions at the bound; the default rule: 51
  sweeps, none at the bound, 66 relaxed decisions traced. Passes.
- Sandbox ctests (`ctest -R ^tests/sandbox/`, 216 tests) with
  `TOIT_SANDBOX_GC_VERIFY=1`, `SWEEP_MIN_KB=0`, the default rule:
  `rust-sweep-all` **216/216**, `rust-evacuate-all` **216/216**,
  `rust-minor-evacuate-all` **215/216**: `tests/sandbox/cli/
  large-array-chain-snapshot` timed out at its 120 s limit, and does so with
  rule 0 too (`logs/ctest-lacs.txt`: 120.8 s rule 2, 121.4 s rule 0, the
  machine at load 80-110): the verify mode's walks under load, not the rule.
  The refusal tests (`sweep-refusal-test`, `evacuate-refusal-test`) are in
  the 216 and pass: their refusal steps within their tolerance (they run
  without a floor, where no decision changes). In these suites no decision
  was relaxed (the hosts' default floor is 0; no trusted page refused).

## 63. Classic ESP32: the rule, the waste rule, and the configuration chosen [measured]

**Firmware and method.** Every firmware built from `gc/bound-rule-measure`
(this branch's policy commits plus the two image-placement commits of
`fix/image-cache-offset`, cherry-picked; `scripts/build-s11.sh`, one device
build tree) and flashed with that branch's `tools/firmware.toit` (a
snapshot, `FWTOOL`): every program image at 5 KB within the 16 KB cache way,
as in stage 9. The default firmware `f2st` (C++ collector, statistics) and
configuration A of stages 7-9 (`x-me-y0a25+ms.fs.pd@ysTkuF`: the evacuating
combined mode, aging 25 %, the old pages' tails as waste, the three speed
features, the stage-5 cuts) with knob letters: the bound rule `0`/`1`/`2`;
`v` the waste divisor 2; `w` the tails not counted; `h` the tails counted
for the system process only (`TOIT_SANDBOX_GC_WASTE_TAILS=2`). `w-` = with
the measurement patch `why2.patch` (the reasons, never committed). The
gendrv driver as in stages 7-9 (six trusted workloads, dl90, the sandboxed
gc-strings and gc-worker), on e1 and e2; **every run after a full erase and
flash** (the boards were shared: section 68). GC Mcyc = medians per board.

**The rule alone gains 2-4 %; the waste rule takes its place.** With the
patch (same patch, nearly the same layout), six trusted workloads, GC Mcyc
(x the default), e1 / e2, 2-3 runs per board:

| configuration | e1 | e2 | wall s e1 / e2 | service20x2 per run: compactions by bound / waste / try-hard; sweeps |
|---|---|---|---|---|
| w-A0 (the rule before) | 1,987 (1.27) | 2,016 (1.29) | 50.38 / 50.57 | 184 / 6 / 2; 24 |
| w-A1 (growth mark relaxed) | 1,907 (1.22) | 1,934 (1.24) | 50.12 / 50.21 | 55 / 43 / 6; 80 |
| w-A2 (also a refused page) | 1,947 (1.24) | 1,935 (1.24) | 50.34 / 50.29 | 0 / 91 / 12; 72 |
| w-A1v (rule 1, waste divisor 2) | 1,842 (1.18) | 1,820 (1.17) | 49.76 / 49.74 | 54 / 40 / 10; 78 |
| w-A2v | 1,863 (1.19) | 1,866 (1.19) | 49.81 / 49.85 | 0 / 90 / 12; 76 |
| w-A1w (rule 1, tails not waste) | 1,755 (1.12) | 1,701 (1.09) | 49.35 / 49.07 | 76 / 2 / 28; 127 |
| w-A2w | 1,747 (1.12) | 1,730 (1.11) | 49.33 / 49.33 | 0 / 36 / 40; 192 |
| w-A0h (rule 0, tails for the system process only) | | 1,948 (1.25) | / 49.89 | 97 / 0 / 0; 18 |
| **w-A1h** (rule 1, tails for the system process only) | 1,658 (1.06) | 1,692 (1.08) | 48.27 / 48.52 | 72 / 2 / 11; 74 |

(Reasons from the GCWHY lines, both boards' runs averaged; lines the other
core garbled are dropped: about one in ten for service20x2.
`logs/explore-summary.md`, `logs/explore-reasons.txt`.)

Reading:
- **Relaxing the bound moves the compactions to the waste rule.** Below
  the growth mark the rule-0 compactions of service20x2 (184 per run)
  become, under rule 1, 55 compactions at the remaining bounds (refused
  pages), 43 by the waste rule and 80 sweeps; under rule 2, 91 by the waste
  rule. The waste rule counts the old pages' free tails (A's
  `WASTE_TAILS=1`, SMALLHEAPS.md (P)): with whole-page promotion every
  small heap has at least a page of tails, so the waste rule's threshold,
  max(1 page, kept / 8), is met at nearly every full collection. Stage 7's
  estimate (A at about 1.04x, section 40) assumed the bound compactions
  would sweep; they compact by the waste rule instead: rule 1 alone gains
  2-4 %.
- **Rule 2 gains nothing over rule 1 and escalates.** Its sweeps at a
  refused page often empty no page, the retry is refused again, and
  attempt 2 compacts every heap (try-hard 2 per run under rule 0, 6 under
  rule 1, 12 under rule 2; with the tails off 28 against 40). So the
  default is rule 1 (commit 64b165c61).
- **Neither change alone, both together.** Rule 0 with the tails for the
  system process only (w-A0h) is 1.25x: below the mark the bound compacts
  first, whatever the waste rule says. Rule 1 with the tails as before
  (w-A1) is 1.22-1.24x. Rule 1 with the tails off (w-A1w) is 1.09-1.12x,
  but the system process then keeps its sparse promoted pages: 85.5 KB
  free at the driver's start against 102-104 KB (the system heap 10 pages
  against 6), and dl90 runs out of memory. **Rule 1 with the tails counted
  for the system process only (A1h): 1.06-1.08x, the start memory of A
  (102 KB), dl60 and dl90 complete.** The tails rule keeps the long-lived
  system heap dense; the workloads' heaps sweep below the mark.

**A build hazard, found and corrected.** The first "unpatched" A1h firmware
was the binary of w-A1h: built right after it with the same Kconfig string,
it recompiled nothing (`fw.sh` restores the patched files from the worktree
with their old modification times, older than the patched objects), and an
A0h built the same way recompiled one file against objects of the patched
headers and stopped at boot with a LoadProhibited exception in
`ObjectHeap::retrying_primitive` (three runs on e2; `logs/broken0h-*`, a
field-offset mismatch between objects, not the collector: the same
configuration built from an empty tree runs). Those firmware's runs are
kept as `logs/why2bin-*` and `logs/broken0h-*` and used only as runs of
w-A1h; A1h and A0h were rebuilt from an empty build tree (`build-s11.sh`
FRESH=1: 175 files compiled each; toit.bin 1,499,696 B for both, the same
size). Every other firmware of this stage
was built after a firmware with another Kconfig string (181-197 files
compiled, sizes consistent).

**The chosen configuration against the default and A, without the patch**
(each run after a full erase and flash; `logs/tables-s11.md`). A1h ran 3 times
on each board (the A0h control could not be run in this stage: the other
agent held both boards for most of its last hour; A0 and A1h differ by 16
B, and the sandboxed workloads serve as the control):

| | default firmware (`f2st`) | A, the rule before (`A0`) | **A1h** (rule 1, tails for the system process only) |
|---|---|---|---|
| GC Mcyc, six trusted (x default) | e1 1,565 / e2 1,562 | e1 1,838 (1.17) / e2 1,853 (1.19) | **e1 1,601 (1.02) / e2 1,569 (1.00)** |
| GC Mcyc, gc-strings / gc-worker (sandboxed) | 42 / 428 | 59-60 / 615-618 | 60-61 / 611-614 |
| wall s, six trusted: median of 6 (min-max) | 44.88 (44.76-45.06) | 50.14 (49.89-50.21), +11.7 % | **49.02 (48.80-49.11), +9.2 %** |
| longest collection ms (six / all) | 12.3 / 16.6-16.8 | 22.7 / 31.1-31.3 | 22.8 / 30.9-31.0 |
| free at the driver's start KB | 107.9-108.0 | 103.6 | 103.6 |
| least free at a collection KB | 3.5-4.1 | 1.6-2.2 | 2.4-2.5 |
| sum of the workloads' peaks KB | 428 | 544-564 | 600-620 |
| dl60 / dl90 completed (of 6) | 6 / 0 | 6 / 6 | 6 / 6 |
| toit.bin B | 1,467,120 | 1,499,680 (+31.8 KB) | 1,499,696 (+31.8 KB) |

So against the default firmware the chosen configuration is at 1.00-1.02x
the GC cycles (A: 1.17-1.19x; stage 9's A 1.15-1.16x) and +9.2 % wall time
(A: +11.7 %; stage 9: +12.5 %); it holds about 40-75 KB more in the sum of
the workloads' peaks than A (it sweeps where A compacted: the memory the
rule trades for time) and 170 KB more than the default; the least free
memory at a collection, the start memory, the longest pause and dl60/dl90
as A.

Per workload (e1; GC Mcyc per run, average of the runs, x the default;
collections per run: C++ scavenges / mark-compacts; proved minor /
compactions / sweeps):

| workload | default | A (rule 0) | A1h |
|---|---|---|---|
| dl30 | 341: 1,665 / 81 | 362 (1.06): 382 / 93 / 6 | 213 (0.62): 282 / 30 / 41 |
| dl60 | 420: 1,634 / 82 | 311 (0.74): 198 / 48 / 2 | 277 (0.66): 191 / 36 / 12 |
| alloc30 | 192: 1,684 / 0 | 230 (1.20): 825 / 0 / 1 | 188 (0.98): 681 / 0 / 2 |
| steady40 | 30 | 37 (1.24) | 32 (1.06) |
| alloc20x3 | 395: 2,541 / 4 | 475 (1.20): 1,253 / 21 / 2 | 489 (1.24): 1,251 / 8 / 10 |
| service20x2 | 155-188: 506 / 17 | 465 (2.5): 422 / 225 / 24 | 443 (2.4): 381 / 144 / 92 |
| gc-strings / gc-worker (sandboxed: no policy change) | 42 / 428 | 58 / 618 | 60 / 612 |

Reading: the gain is dl30, dl60, alloc30 and steady40: their full
collections below the growth mark sweep (dl30: 93 -> 30 compactions, 41
sweeps), and the containers' tails no longer force compactions; alloc30
falls to the default's cycles (0.98x). service20x2 moves 80 compactions per
run to sweeps, but its sweeps keep nearly every page (0.67 against 1.0-1.26
Mcyc per collection) and it escalates to try-hard more often (11 per run
against 2 in the w- runs): 2.5x -> 2.4x; alloc20x3 unchanged (its cost is
the aging minor collections). The sandboxed controls are equal (60 / 612
against 58 / 618): A0 and A1h differ by 16 B. **The wall time moves less
than the GC cycles**: the patched binary of the same configuration (w-A1h,
1.06-1.08x GC cycles) ran the six workloads in 48.3-48.5 s, the unpatched
A1h (1.00-1.02x) in 48.8-49.1 s: the mutator's flash-cache layout (stages 7 and
9: 1-4 % between firmware that differ in code and rodata) is as large as
the policy's effect on the wall time.

## 64. Hosts: GENSWEEP.md 8's small and multi-process workloads [measured]

`scripts/host-small.sh` (`logs/host-small.txt`): `small-load.toit` alloc
100 KB x 40, alloc 200 KB x 20 in 3 processes, steady 200 KB x 40, service
100 KB x 20 with 2 clients; `rust-minor-evacuate-all` and
`rust-minor-sweep-all`; rule 0 against rule 2 (2 includes 1's relaxation);
2 repetitions; without a floor (the hosts' default) and with the simulated
system heap below the growth mark from the start (`-Xsandbox_system_heap=1MB
-Xsandbox_heap_floor=1MB -Xsandbox_growth_headroom=1MB`).
- **Without a floor no decision differs**: the same numbers of minor and
  full collections, sweeps, evacuations and waste compactions under both
  rules in every single-process run (alloc 100: 1,216 minor, 465 full: 285
  sweeps, 180 evacuations, evacuate mode), and within the multi-process
  runs' own run-to-run spread (3 x alloc 200: 366-380 full collections).
  No collection was relaxed (`relaxed:` lines absent): the growth mark
  needs a floor, and no trusted page was refused.
- **With the floor**, rule 0 compacts every full collection at the bound
  (alloc 100: 597 compactions; 3 x alloc 200: 460; service: 207); rule 2
  makes them the waste rule's (alloc 100: 253 sweeps and 144 waste
  compactions of 397 full collections; 3 x alloc 200: 209-222 sweeps of
  253-270; service: 53 of 79-80), the decisions of the runs without a
  floor in the sweep mode; in the evacuate mode no evacuation below the
  mark (the room margin).
- **Instruction counts were not measured**: this machine has no `perf`,
  and GENSWEEP.md 8's counter glue (`mk-msrc.sh`) was not rebuilt; the
  microseconds of the GC lines vary by 2-3x between identical decisions at
  the machine's load of 80-110 and are not reported. Since the decisions
  without a floor are the same, the hosts' instruction counts of GENSWEEP.md
  8 stand for the default configuration [inferred from the decisions].

## 65. Soaks and the ESP32-C6 [measured]

**Soaks** (15 minutes each, `gendrv-soak.toit`, the same time on two boards;
`scripts/soaksum.sh`, `logs/e[12]-*-soak-r1.txt`):

| soak | board | rounds | dl60 out of memory | dl90 out of memory | restarts, crashes | least free at a collection KB | free after a round KB (first -> last) | GC Mcyc |
|---|---|---:|---:|---:|---|---:|---|---:|
| A (rule 0) | e2 | 13 | 2 | 13 | 0, 0 | 0.0 | 106 -> 81 | 45,214 |
| **A1h** | e1 | 14 | 1 | 14 | 0, 0 | 1.9 | 106 -> 77 | 42,926 |
| w-A1h (the measurement-patched binary: section 63) | e1 | 14 | 3 | 14 | 0, 0 | 1.7 | 105 -> 75 | 43,929 |
| (stage 9: the default) | e1 | 16 | 6 | 17 | 0, 0 | 1.6 | 115 -> 86 | 35,108 |

No restart, panic, Guru Meditation or stack overflow; out of memory only in
dl60 and dl90, as before; A1h runs one round more in the 15 minutes and
drifts 29 KB over its 14 rounds (A: 25 KB over 13), and runs out of
memory in dl60 once (A: twice; the patched binary three times).

**ESP32-C6** (`...5959032636`, `gendrv-c6` with the ballast to 128 KB free,
160 MHz, 3 runs each; `A0` and `A1h` of the same size, so the same layout):

| | default `f2st` | A (rule 0) | A1h |
|---|---|---|---|
| GC Mcyc, six trusted (x default) | 885 | 810 (0.92) | **726 (0.82)** |
| GC Mcyc, gc-strings / gc-worker | 21 / 301 | 31 / 350 | 31 / 349 |
| wall s, six trusted (runs) | 46.20 46.17 46.17 | 47.54 47.62 47.68 (+3.2 %) | **47.27 46.71 46.82 (+1.4 %)** |
| longest collection ms (six / all) | 14.9 / 20.9 | 25.5 / 35.6 | 24.6 / 34.9 |
| least free at a collection KB | 13.8 | 18.6 | 18.7 |
| sum of peaks KB | 432 | 628 | 652 |
| dl60 / dl90 completed (of 3) | 3 / 0 | 3 / 3 | 3 / 3 |

Per workload A -> A1h: dl30 0.63 -> 0.49x, dl60 0.68 -> 0.63x, alloc30 1.21
-> 0.67x, steady40 0.65 -> 1.03x, alloc20x3 1.25 -> 1.28x, service20x2 1.56
-> 1.62x (the C6 with 128 KB free runs above the growth mark more often:
A already sweeps or evacuates there; A1h's gain is the sweeps below the
mark and the containers' tails).

## 66. Promotion granularity with the rule changed [measured, analysed]

**How much whole-page promotion still costs** (classic ESP32, `w3-A2`:
A with rule 2 and the measurement patch `why3.patch`, which counts per
heap the promoting minor collections (those that did not keep their page
young), the pages they promoted, the bytes those pages held and the young
bytes they collected; e1, 2 runs summed; `scripts/why.sh`, `logs/tables-s11.md`):

| workload | minor collections | promoting | pages promoted (per promoting minor) | fill of the promoted pages | bytes promoted KB | free tails left KB | old-space growth / bytes promoted |
|---|---:|---:|---|---:|---:|---:|---:|
| dl30 | 658 | 638 | 1,130 (1.77) | 60 % | 2,694 | 1,826 | 1.68 |
| dl60 | 388 | 378 | 716 (1.89) | 59 % | 1,703 | 1,161 | 1.68 |
| service20x2 | 668 | 569 | 1,025 (1.80) | 73 % | 2,983 | 1,117 | 1.37 |
| alloc20x3 | 2,504 | 69 | 74 (1.07) | 40 % | 118 | 178 | 2.51 |
| alloc30 | 1,662 | 7 | 11 (1.57) | 67 % | 29 | 15 | 1.51 |
| steady40 | 556 | 10 | 16 (1.60) | 87 % | 56 | 8 | 1.15 |
| gc-strings / gc-worker (sandboxed) | 7 / 10 | 7 / 10 | 7 / 10 (1.00) | 70 / 83 % | 20 / 33 | 8 / 7 | 1.43 / 1.21 |


Reading: where minor collections promote (dl30, dl60, service20x2: 85-97 % of
them), every promoted page is 59-73 % full, so the old space grows by
1.37-1.68 times the bytes it receives; the C++ collector's old space grows by
the bytes it promotes (a bump and free-list allocator), and it promotes
only what survived two scavenges, so its growth per young byte is lower
still [not measured on the device: the default firmware's statistics do not
count promoted bytes; on hosts SMALLHEAPS.md 2 found 3 kB per MB against
18 kB]. Where aging works (alloc20x3, alloc30, steady40: 96-99 % of the
minor collections keep their page young) promotion is rare and whole-page
promotion costs little memory; there the cost is the aging collections
themselves (alloc20x3's 1,239 minor collections per run cost 513 Mcyc
against 2,541 scavenges at 385, section 63). With the stage-11 policy
(section 63) the remaining gap is service20x2 (2.4x: about 240 full
collections per run against the C++ collector's 18) and alloc20x3 (1.24x:
the aging minor collections).

**The routes, re-evaluated with 4 KB pages and today's proved pieces**
(SMALLHEAPS.md section 3: (a) survivors evacuated into the last old page's
tail, (b)/(c) a mid-page young boundary, 6-10 agent-weeks each). The
question asked: can the survivors go into the old space's free room with
the evacuation's proved copy and update (`evcopy`, `evupdate`, `evst`), the
sweep (`gsweep`) and the minor chain's theorems, without the statement
changes SMALLHEAPS.md priced?

- *Targets as they are stated.* `evplace::ev_ok` sends every evacuated
  object to a page `dpg < c.nf` of the from table with `mfree(h, mk, dpg)`
  (no marked object on it); `evst::sel_ok` takes as targets exactly the
  pages whose top after the sweep phase is 0, and `evshared::tdense` fills
  a target densely from offset 0 (`dstart(ds, pl, p, 0)`;
  `evcopy::lemma_top0_mfree`). An old page's free tail is none of this: the
  page is not in a minor collection's from table, and its prefix holds
  objects.
- *A shared "promotion page" P in the from table* (the brief's idea: one
  whole page owned by the old space, kept open across minor collections,
  its prefix old objects). Put into the minor collection's from table, P's
  prefix objects are from-space objects of the collector's heap. The minor
  collection marks only what its roots (stacks, gathered remembered slots)
  reach, and old-to-old references are not traced, so most of P's prefix
  is UNMARKED: `mfree(P)` would hold, but the sweep phase would make those
  live old objects fillers (P's top after the sweep is its last marked
  object's end), and a target is filled from offset 0 over them. Marked
  instead (the glue hands every prefix object to the collection as a root:
  at most one page of objects, traced again each minor collection, as
  aging traces its kept page), they keep their place (`ev_ok`'s kept
  clause) and `mfree(P)` is false: P is no target. **So `mfree` is not
  satisfiable in a useful way: either the prefix is dead to the collector
  or P is no target.**
- *The smallest statement change found*: targets that may hold marked
  objects below a start offset. (1) `ev_ok`'s target clause "`mfree(dpg)`"
  becomes "every marked object of `dpg` lies below `start(dpg)`, and the
  evacuated objects above it"; `sel_ok` takes pages whose top after the
  sweep phase is below the page's last word, with `start(p) = tup0[p]`;
  `tdense` from `start(p)` instead of 0; `evcopy`'s bump allocator starts
  there (`lemma_top0_mfree` becomes "below the start, the swept objects");
  the line-word tag `TG_MARK` of a target page must not clash with a page
  that also keeps objects (a target's line words are written by the tag;
  a swept page's line words are not read after the sweep: to be checked
  in the proof, not assumed). (2) A minor driver over the evacuating
  collection: from table = the young pages plus P, P's prefix objects as
  roots (so marked and kept), the young pages all evacuated (`ev`), P and
  fresh pages as targets; `gmin`'s reduction (gather, the shadow, scatter)
  and `gscan`'s `lemma_old_words` reused; a new end-to-end theorem (the
  `gspec` of this driver) and the next old space's tiling (P's tiling
  extended by a dense run: `tiling::lemma_otiled_append`'s shape). (3)
  T2's relinking sentence (no page kept young; P stays the promotion page,
  overflow into fresh pages), E6's `old_ok` citation, E8 ("the young pages
  are the from-space" gains P), and the gen-glue model-checker jobs.
  Change (1) is useful on its own: a full evacuation could then fill the
  free tails of kept pages (less waste after an evacuation).
- *Estimate*: (1) 1-2 agent-weeks (evcopy's allocation and density proof
  with an offset; the other `ev*` modules take `start` as a parameter);
  (2) 2-3 agent-weeks (the driver and its chain theorem; the reduction
  exists); (3) about a week (texts, glue, jobs, device measurement):
  **4-6 agent-weeks** against SMALLHEAPS.md's 6-10 for (a), because P stays
  a page of the from table (no destination outside it, `dpg < c.nf` holds)
  and the copy and update are proved. Not days: **no prototype was made**.
- *What it would buy* (an estimate from the counts above, not measured):
  a promotion page removes the tails: the old space of dl30, dl60 and
  service20x2 would grow by the promoted bytes instead of 1.37-1.68 times
  them, so their limit and page-refusal full collections fall by roughly a
  quarter to two fifths; for service20x2 (about 270 of its 460 Mcyc are
  full collections under the stage-11 policy) that is about -70 to -110
  Mcyc, 2.4x to about 1.9-2.0x the default; aging could then be switched
  off, whose re-traced survivors are alloc20x3's gap (its minor
  collections at 0.41 against a scavenge's 0.15 Mcyc), if the promotion
  page keeps the small heaps' limits from filling (not measurable without
  the prototype). Six trusted workloads: from 1.02x to roughly 0.90-0.95x
  the default's GC cycles [estimate].

## 67. What is unproved, with the plans [plan]

The bound rule is policy: nothing of it is a proved statement, and no
proved statement changed in this stage. Its parts and their backing:

| part | backing now | plan |
|---|---|---|
| (P1)-(P4) of `rust_sweep_decide` (try-hard, another process, the kept bounds, sandboxed heaps) | *model-checked*, one page ILP32 (fast tier), the rule symbolic; mutants killed | the slow tier's sweep and evacuation jobs (listed in section 62) at the next slow run: no harness change needed |
| (P5) no evacuation after a refused page | *model-checked* only by the slow evacuation jobs (none run here); *reviewed* | `gc-rebuild-evac/ILP32` and `gc-rebuild-evac-nopage/ILP32` at the next slow run (about 40 min and 30 min CPU) |
| "every refusal follows a try-hard compaction" (G1) | (P1) model-checked; the retry loops *reviewed*; the refusal tests *tested* | a model-checker job of the loop itself: `v2_allocate`'s three attempts and `Scheduler::gc`'s try-hard path extracted, `TwoSpaceHeap::collect` reduced to `rust_sweep_decide` plus a stub of the collection, the allocation any result; property "an allocation returns null only after a collection of its heap with `try_hard` that compacted". About 2-3 days (the scheduler's locks and the preemption wait are the hard part: stubbed as the cross-process path being taken or not, any) |
| G2's proactive part, weakened for trusted heaps below the growth mark | *reviewed*: the sandboxes' own requests (floor refusal, start short of memory) compact the trusted heaps they reach; *tested*: `sweep-test`'s mark scenario (decisions), the device runs (no sandbox start or growth failed: gcload's two sandboxed workloads ran in every run) | a host test with a sandbox that must start below the growth mark while a trusted heap sweeps (the start's `CROSS_PROCESS_GC` retry then compacts it): a day |
| `TOIT_SANDBOX_GC_WASTE_TAILS=2` | a waste-rule optimization (no guarantee rests on it); *model-checked*: `gc-sweep-tails` (the tails change nothing outside the waste rule and only add waste), with "whether they count for this heap" any value [since stage 12 (review A6) the knob also lifts the system process's rule 0, since 2026-12-20 only when the waste rule counts its tails (generations active for its heap); SWEEP.md 6.1] | none needed |
| the device configuration (the combined evacuating mode, aging, the speed features, the stage-5 cuts) | experimental build only (Kconfig `TOIT_SANDBOX_RUST_GC_EXPERIMENT`); its texts are the hosts' (PROPOSED T1/T2 and the sweep and evacuation texts, in force for hosts since 2026-12-19) | making it the default collector needs the device build of the minor, sweeping and evacuating collections out of the experiment option (CMake/Kconfig and the texts' scope: SWEEP-EVACUATE "Where it runs", T1/T2 section 0), the model-checker jobs' device variants for the combined glue (`device-mc-check.sh` lists the families), and the main line's decision on the configuration (this stage's A1h) |
| sub-page promotion (section 66) | design only | 4-6 agent-weeks: the target offset in `ev_ok`/`sel_ok`/`tdense`/`evcopy` (1-2), the evacuating minor driver and its chain theorem (2-3), texts, glue, jobs (1) |

## 68. Changes, boards, what remains

**Commits on `gc/bound-rule`** (no proved statement, no Verus file, no
assumption text in CONTRACTS.toml/TRUSTED.md changed; the PROPOSED policy
wording in SWEEP.md 6.1, EVACUATE.md 9.2/9.8, GENSWEEP.md 2.4/8.3, for the
review): e425b506a (the rule, harness, mutants), ec3853db4 (the relaxed
trace, sweep-test's mark scenario), 0c8b31c9c (sweep-tails stand-in,
texts), 83d34cd5a (`WASTE_TAILS=2`), 64b165c61 (default 1), and the
DEVICE-GEN.md commits. **Functions changed** (for the integration and the
off-thread line): `src/sandbox_gc.cc` `TwoSpaceHeap::rust_sweep_decide`,
`TwoSpaceHeap::collect` (one call), new `rust_sweep_bound_rule`,
`rust_sweep_count_relaxed`, `rust_sweep_waste_tails_mode`,
`rust_sweep_tails_counted` (and `rust_sweep_waste_tails` now reads the
mode), the summary print (`rust_sweep_summary`), comments in
`copying_allocate_slow`; `two_space_heap.h`: `rust_sweep_relaxed_`;
harnesses `gc_rebuild.cc`, `sweep_tails.cc`; `mc-mutants/gc-rebuild.sh`,
`model-check-jobs.sh` (one slow mutant), `run.sh` (one mutant's search
string follows a changed comment); `tests/sandbox/rust-gc/sweep-test.toit`.
The measurement branch `gc/bound-rule-measure` (the policy commits plus the
two image-placement commits) is not for merging.

**Measurement only, never committed**: `scripts/why2.patch`, `why3.patch`
(the reasons and promotion counters), the knob letters of `fw-gen.sh`.

**Boards and coordination.** e1, e2 (classic ESP32) and the C6
`...5959032636` under the shared lease (`~/tmp/esp32-use`, owner
`agent2-boundrule`; one claim per capture, renewed every 2 minutes by a
heartbeat tied to a marker file, released at the capture's end; no renewal
failed), the lines in `~/tmp/esp32-use2.txt` (a note there names this
owner; the off-thread agent writes to the same file as `agent2-offthread`).
`~/tmp/esp32-use1.txt` (the other agent) showed no use today. The
off-thread agent used e1, e2 and the C6 in between our captures all day;
twice (09:56-10:03 UTC) it flashed its firmware between two of our
captures, and our runs r3 of `w-A0` then ran ITS firmware after our reset
(no GCWHY or GCGEN2 line): those two logs are kept as `logs/otherfw-*` and
not used; from then on every run flashes after a full erase
(`run-gen.sh` FLASHALL). Every flash after `guard.sh` (allow-list, chip
type and MAC); no WiFi, no BLE, no flash read or dump. **Left erased** (esptool erase-flash, no read): the C6 at
11:41 UTC, e2 at 12:59 UTC, e1 at 13:20 UTC; no lease held at the end. The
other C6, the H2, the CH340 device and the FTDI probe were not touched.

**What remains.**
- The slow-tier jobs of section 62, and the mutant ledger.
- The device configuration as the default collector: out of the
  experiment option (section 67).
- service20x2 (2.5x the default's GC cycles) and alloc20x3 (1.3x): the
  first is whole-page promotion's old-space growth (section 66), the
  second the aging minor collections' cost; sub-page promotion (4-6
  agent-weeks) addresses both.
- The layout noise between firmware of different code size (section 63):
  a measurement method that equalises it (the A0h control of this stage,
  or `RPAD` as in stage 7) for every comparison.

# Stage 12: the two device lines combined, the review's fixes, and the wall-time gap (branch `gc/device-combined`)

Branch `gc/device-combined` = `gc/off-thread` (stage 10, head 4b893b699)
with `gc/bound-rule` (stage 11, head e268e453b) merged (18b3020f6), then
the code fixes of the independent review of the bound rule
(`opentoit-sandbox-artifacts/review-bound-rule/README.md`, items A6, A7,
B1, B6, B7: 01b53d86a, b57b0c5c6), and one hot-list change for an
experiment option (a9148f940). The trusted-text wording of the review
(A1-A5) is applied by another engineer on the in-force texts; no trusted
text, proof or proof statement changed here. Measurement firmware from the
local branch `gc/device-combined-measure` = this branch + the two
image-placement commits of `fix/image-cache-offset` (every program image
at 5 KB within the classic ESP32's 16 KB cache way; checked for the default
and A1h512: both images at 0x3f425400 / 0x3f43d400, way offset 5,120,
`logs/placecheck.txt`); every firmware built from an EMPTY build tree
(`scripts/build-s12.sh`; stage 11's hazard) and flashed after a full erase
with the fixed firmware tool (`FWTOOL`). Durable copy, scripts, logs:
`opentoit-sandbox-artifacts/gc-gen-device/combined/` (`README.md`).

## 69. The merge, the review's fixes, checks [code, checked]

**Merge.** Only this document conflicted: stage 11's sections 52-59 are
61-68 here (after stage 10's 52-60), and the four references to them in
`src/sandbox_gc.cc` and GENSWEEP.md follow. `src/sandbox_gc.cc`,
`two_space_heap.h`, `verified/gc/check.sh`, the harnesses and
`mc-mutants/gc-rebuild.sh` merged without conflict (stage 10 changed none
of the files stage 11 changed but this one).

**The review's code fixes** (the lead's selection; the wording A1-A5 is
not applied here):
- **A6** (`rust_sweep_decide`): the SYSTEM process's heap keeps rule 0
  (every bound compacts, the growth mark included) unless its old pages'
  tails count as waste (`TOIT_SANDBOX_GC_WASTE_TAILS` 1 or 2), so the
  device's system process cannot keep its sparse promoted pages through an
  environment string (the review's option (b)). And the experimental
  build's Kconfig defaults are now the measured configuration:
  `TOIT_SANDBOX_RUST_GC_EXPERIMENT_ENV` = the evacuating combined mode,
  aging 25 %, the stage-5 cuts, rule 1, `WASTE_TAILS=2`;
  `TOIT_SANDBOX_RUST_GC_EXPERIMENT_FEATURES` = mark-scan, fused-slide,
  page-bounds, mark-stack-512 ("default experimental build" = A1h512 of
  section 70). Model checker: `gc_rebuild.cc` models the process kind
  (system, trusted container, sandboxed: `policy.kind_` any) and gains the
  property "the system process's heap at a bound (floor, growth mark,
  refused page or allocation, quota) compacts unless its tails count as
  waste" (these jobs compile no generations: the tails never count there);
  `sweep_tails.cc` (with generations) models the kind and gains
  `tails_system_rule` ("with the knob off the system process's heap
  compacts at the growth mark and at a refused page, whatever the rule");
  its two properties now exclude the one case where the knob also switches
  the rule (the system heap whose tails count). Mutants:
  `gc-rebuild-sweep-system-rule`, `gc-sweep-tails-system-rule` (both
  widths). Host test: `sweep-test`'s mark scenario runs a third time with
  `WASTE_TAILS=2` (rule 0: 76 compactions at the bound; default rule: 49
  sweeps, 2 compactions at the bound, those of the system process; with
  its tails counted: 51 sweeps, 0 at the bound).
- **A7**: the reviewer's product-risk statement is in the Kconfig help of
  `TOIT_SANDBOX_RUST_GC_EXPERIMENT` and in this document's head.
- **B1**: `-mark-rule` is now the precise mutant (rule 0 read as rule 1
  for trusted heaps only: `rule = rust_sweep_bound_rule() == 0 ? 1 :
  rust_sweep_bound_rule();`, P3 only); `-sandbox-rule` re-targeted to the
  new code shape; new slow mutant `gc-rebuild-evac-nopage-forced` (the
  forced evacuation without its `!refused_page` test; in
  `model-check-jobs.sh`'s slow list).
- **B6**: `rust_sweep_relaxed_` counts only decisions the relaxed rule
  turned into a sweep or an evacuation. **B7**: `WASTE_TAILS` takes "1"
  and "2" only; the typo; the code comment on G2's carriers says when the
  floor's cross-process request is off; `fw-gen.sh`'s comment.

**Checks** (logs in the artifacts directory):
- `verified/gc/check.sh` (all configurations, A512 included): all checks
  passed (`logs/check-gc.log`). `verified/check.sh --only
  verus,verus32,verus-cargo,verus-gc,rlimit-margin,audit`: passed
  (`logs/check-verified.log`).
- Model checker, fast tier with mutants, own `ACXX_WORK`
  (`scripts/mc-fast.sh`): `gc-rebuild` "failures: 0, no verdict: 0":
  `gc-rebuild-sweep/ILP32` 0 of **1644** properties failed (one more than
  stage 11: the system-process property), every mutant violates its
  property (`-hard`, `-other`, `-nopage`, the precise `-mark-rule`,
  `-sandbox-rule`, the new `-system-rule`, and the older ones);
  `gc-sweep-tails` both widths 0 of 103 failed, its three mutants
  (`-small`, `-less`, the new `-system-rule`) violate their properties
  (`logs/mc-gc-rebuild-fast.log`, `mc-gc-sweep-tails-fast.log`);
  `scheduler-*` (the hand-off's families, model-checker jobs and the
  VeriFast entries of the same names): 101 ok, 11 failed for want of the
  32-bit renderings (a filtered `run.sh` does not run `render.sh --check`,
  which writes `$ACXX_WORK/gen/ilp32`; "No such file
  '../model/constants.h'"); after `render.sh --check` those 11 (the ILP32
  entries of `scheduler-ready-dispatch`, `-gc-workers`, `-gc-targets` and
  `device_entries:pages`) pass with their mutants
  (`logs/mc-scheduler--fast.log`, `mc-rerun-*.log`); all 13
  `scheduler-worker-handoff*` jobs and mutants ok.
- The lead's request (review A1): `gc-rebuild-evac/ILP32`,
  `gc-rebuild-evac-nopage/ILP32` and the new `-nopage-forced`
  (`scripts/mc-slow-evac.sh`): **no verdict in this stage**: from 14:45
  to the stage's end (16:25 CET) the first job waited for its 6 GB in the
  shared model-checker memory pool (held by other runs' fast tiers; 50
  fast and 128 slow jobs waiting). It was restarted with its work
  directory outside the worktree's `build/` and keeps running after this
  stage; its verdicts go to the artifacts' `logs/mc-slow-evac.out` and
  `logs/mc-slow-gc-rebuild-evac*.log`. Until they report, P5 ("no
  evacuation right after a refused page") and its two mutants are
  unchecked (reviewed only), as stage 11 said.
- `render.sh --check` ok; the verification epoch "1a26eb71: recorded"
  (no watched input changed; not updated); `mc-pitfall-check.sh` ok (the
  listing in the worktree's `build/`); `device-mc-check.sh` ok;
  `counter-access-check.sh` ok (82 accesses, all listed).
- Host build with all four collector options (`build/host`): sandbox
  ctests in `rust-minor-evacuate-all` with `TOIT_SANDBOX_GC_VERIFY=1`:
  214/216 at first: `sweep-test` failed on the A6 change (its mark
  scenario expected no compaction at the bound: the system process's
  heap now compacts there; test adapted, passes) and
  `cli/large-array-chain-snapshot` timed out at 120 s (as in stages 10 and
  11, at load 60-100: the verify mode's walks). External, messaging, RPC
  and TLS ctests 50/50; the hand-off and foreign-thread ctests 20/20 each
  (`--repeat until-fail:20`).
- **Default build identity**: the default classic-ESP32 firmware (`f2`)
  from this branch's head (a9148f940) against `gc/off-thread` (4b893b699):
  16 loaded sections identical, `.flash.appdesc` differs (the
  git-describe string; `logs/cmp-loaded.log`); the default device staticlib
  (`cmpcode.sh`, xtensa-esp32 and thumbv7m): identical after normalization
  (`logs/cmpcode.log`).

## 70. Classic ESP32: the combined configuration A1h512 against the default firmware [measured]

Configurations (`fw-gen.sh` knob strings): default `f2st` (the default
firmware with the GC statistics); **A1h512** =
`x-me-y0a25+ms.fs.pd.m512@ysTkuF1h`: the evacuating combined mode, aging
25 %, mark-scan + fused-slide + page-bounds + mark-stack-512, the hand-off
(stage 10, in every firmware), the bound rule 1, `WASTE_TAILS=2`, the
stage-5 cuts (y s T k u). gendrv: six trusted workloads, dl90, the
sandboxed gc-strings and gc-worker; 3 runs per board (e1, e2), each after a
full erase and flash. Medians per board (e1 / e2); `logs/tables-s12.md`:

| | default `f2st` | **A1h512** | x default |
|---|---|---|---|
| GC Mcyc, six trusted | 1,554 / 1,556 | **1,568 / 1,540** | **1.01 / 0.99** |
| GC Mcyc per workload (e2) | dl30 331, dl60 410, alloc30 195, steady40 28, alloc20x3 406, service20x2 186 | 147, 233, 206, 39, 506, 410 | 0.44, 0.57, 1.05, 1.37, 1.25 (e1 1.30), 2.20 (e1 2.26) |
| GC Mcyc gc-strings / gc-worker (sandboxed) | 38 / 428 | 58 / 622 | 1.51 / 1.45 |
| wall s, six trusted (median; all 6 runs) | 46.48 (46.41-46.65) | **46.51 (46.38-46.58)** | **+0.0 %** |
| longest collection ms (six / all) | 12.3-12.8 / 16.2-16.5 | 18.4 / 25.1-25.4 | 1.5x |
| free at the driver's start KB | 107.9 | 103.5 | -4.3 KB |
| least free at a collection KB | 5.9 | 1.6 / 2.5 | |
| sum of the workloads' peaks KB | 428 | 616-632 | +190-200 KB |
| dl60 / dl90 completed (of 6) | 6 / 0 | 6 / 6 | |
| toit.bin B | 1,467,600 | 1,500,416 | +32.0 KB |

Collections per run (e1; C++ scavenges / mark-sweeps / mark-compacts,
proved minor / compactions / sweeps / evacuations): dl30 1,886/3/97 against
289/31/42/5; alloc20x3 2,539/5/4 against 1,242/11/10/0; service20x2
672/2/17 against 379/148/90/0.

**Expected from the parts, and what it is.** GC cycles at the default's
(expected: below; it is 0.99-1.01x: A512's 1.09-1.10x less the bound
rule's 15 %, plus the hand-off in both); the longest collection 25.1-25.4
ms (expected about 25: it is A512's 25.3); the wall time **at the default
firmware's** (stage 11's A1h: +9.2 %; section 71 says why).

**Attribution: the rule, the tails, the rule with the tails** (e1 / e2, 3
runs; A0, A0h and A1h512 differ only in the Kconfig environment string
and have the same size, 1,500,416 B, so the same layout; A0 = stage 10's
A512 policy):

| | bound rule | `WASTE_TAILS` | GC Mcyc six (x) | wall s | least free KB | peaks KB |
|---|---|---|---|---|---|---|
| A0 (e1) | 0 | 1 | 1,795 (1.16) | 47.82 (+2.9 %) | 0.3 | 560 |
| A0h (e2; the run the review asked for) | 0 | 2 | 1,787 (1.15) | 47.74 (+2.7 %) | 1.2 | 584 |
| **A1h512** | 1 | 2 | 1,540-1,568 (0.99-1.01) | 46.51 (+0.0 %) | 1.6-2.5 | 616-632 |
| (stage 11, w-A1: other build) | 1 | 1 | 1.22-1.24x | | | |
| (stage 11, w-A1w: other build) | 1 | 0 | 1.09-1.12x, start 85.5 KB, dl90 fails | | | |

So the gain is the bound rule's (1.15x -> 1.00x, -1.2 s wall); the tails
setting alone changes nothing under rule 0 (1.16 / 1.15x); under rule 1 it
is what keeps the system process dense (start memory) and stops the
containers' tails from turning the relaxed decisions into waste
compactions (stage 11).

## 71. The wall-time gap, by cause [measured]

**The gap of the real firmware** (gendrv, the statistics build, both
boards; `scripts/gapwall.sh`, `logs/gapwall-f2st-A1h512.md`): per
workload the median wall time, and the part the GC statistic counts
(GCDEV cycles at 240 MHz); the rest is everything outside
`TwoSpaceHeap::collect`:

| workload | wall s default / A1h512 | delta | GC counted | the rest |
|---|---|---:|---:|---:|
| dl30 | 7.96 / 7.07 | -0.89 | -0.77 | -0.12 |
| dl60 | 8.33 / 7.42 | -0.91 | -0.73 | -0.18 |
| alloc30 | 11.07 / 10.75 | -0.32 | +0.04 | -0.37 |
| steady40 | 3.20 / 3.34 | +0.14 | +0.04 | +0.10 |
| alloc20x3 | 11.05 / 10.87 | -0.18 | +0.46 | -0.64 |
| service20x2 | 4.87 / 7.05 | **+2.19** | +0.95 | **+1.24** |
| six | 46.48 / 46.50 | **+0.02** | -0.00 | +0.03 |

**Why stage 11 saw +9.2 % and this firmware +0.0 %.** The same policy at
the same GC cycles: stage 11's A1h ran alloc30 in 11.70 s and alloc20x3 in
12.01 s against its default's 10.44 / 10.02 (+3.3 s of mutator time); here
10.75 / 10.87 against 11.07 / 11.05. These two workloads (and steady40)
move by up to 1 s between firmware whose mutator code is the same
(stage 10's default with the hand-off: 11.21 / 10.92; stage 10's A512:
11.57 / 11.61, steady40 4.33): the placement of the unpinned flash code
they run, which every code-size change moves. The layout spread of THIS
pair, measured by shifting the code after `vm.cc` (fw.sh `PAD`, the
program images stay at 5 KB):

| code after `vm.cc` shifted by | default `f2st` | A1h512 | A1h512 / default | GC Mcyc six, default / A1h512 |
|---|---|---|---|---|
| 0 (e1 + e2, 6 runs each) | 46.48 | 46.51 | +0.1 % | 1,554-1,556 / 1,540-1,568 |
| +44 B (e1, 2 runs) | 46.99 | 46.35 | -1.4 % | 1,575 / 1,574 |
| +1,000 B (e1, 2 runs) | 47.98 (steady40 +1.0 s) | 48.23 | +0.5 % | 1,590 / 1,578 |
| mean of the three | 47.15 | 47.03 | -0.3 % | |

The same firmware moves by 3.2 % (default) and 4.1 % (A1h512) with a
code shift of up to 1 KB while their GC cycles move by 1-2 %; over the
three layouts A1h512 is at the default's wall time (-1.4 to +0.5 %).

**The causes**, in seconds of the six workloads' wall time (A1h512 minus
the default):

| cause | seconds | how measured |
|---|---:|---|
| (1) collector cycles (the statistic) | **-0.00** (dl30/dl60 -1.50, alloc20x3 +0.46, service20x2 +0.95, alloc30 and steady40 +0.08) | GCDEV, the real firmware |
| (2) service20x2 outside the statistic | **+1.24** (stage 11: about +1.0; the PIN build +1.6) | gendrv rest; mechanism below |
| (3) the other workloads outside the statistic (mutator placement) | **-1.21** at this layout (stage 11's firmware: about +3.3 in alloc30 and alloc20x3 alone); over the three layouts above the total gap moves from -0.65 to +0.25 s | gendrv rest; PAD builds |
| total | **+0.02** | |

The mechanisms, from the performance monitor (`TOIT_HW_PERF` with the
MEASUREMENT-ONLY `scripts/hpx.patch`, never committed: Scheduler::gc
split by where it was called (inside the core's allocation call or inside
`Interpreter::run`), a bracket around all of `ObjectHeap::gc`, one around
`copying_allocate_slow` and one around the C++ `new_space_allocation_
failure`; driver `gendrv-hpa`: the six workloads six times each, one
counter mode per run; e1; `scripts/hpsum.awk`, `gap.awk`,
`logs/gap-hpt-f2st-A1h512.md`) and the stall-PC samples
(`TOIT_HW_PERF_STALL_SAMPLES`, driver `gendrv-hps`; `scripts/stallcmp.sh`,
`logs/stallcmp-*.txt`). Both instrumented pairs land at OTHER layouts
than the real firmware (their code is 3 KB larger): there A1h512 is +8.7 s
(hpt) with the collector's own cycles at 2.0-2.2x the real firmware's in
alloc20x3 and service20x2 — itself a demonstration of (3) — so their
seconds are not the real firmware's; their counts and instructions are:
- **(a) the allocation path.** The core's inline bump allocation is the
  same in both (the window is the current page); its calls into C++ are
  FEWER with A1h512 (per run 195-842 against 344-1,247: the window is a
  4 KB page, the C++ new space ends sooner). The proved modes' page
  refill, `copying_allocate_slow`, runs once per 4 KB page: 586-4,222
  times per run (service20x2 2,805; alloc20x3 4,222), about 9,000
  instructions each (its callees: the young-space and table bookkeeping,
  `allocate_chunk`, the page's mark bits), 77 % of its cycles code-fetch
  stalls (unpinned flash); 42-94 kcyc per call in the hpt layout, 827 Mcyc
  per round there. The C++ heap's counterpart (`new_space_allocation_
  failure`) costs 0.3-3 kcyc per call; its refill is the scavenge, which the
  statistic counts. The refill is inside the primitives where they
  allocate: service20x2's send / receive primitives cost +23 / +32 kcyc
  per call.
- **(b) the write barrier**: the same code in both builds (the core's
  `view::write_barrier` and `GcMetadata::insert_into_remembered_set`);
  the interpreter's instructions differ by +8 M of 947 M (dl30), +10 M of
  852 M (alloc30), +1 M of 437 M (steady40): under 1.2 %, barrier and the
  inline allocation included.
- **(c) collection time outside the statistic**: `ObjectHeap::gc` outside
  `TwoSpaceHeap::collect` is SHORTER with A1h512 (-0.50 s in the hpt
  pair, one garbled service20x2 run corrected: the statistics' own heap
  walks and the limit updates, per collection; the default collects 2-5x
  more often in all but service20x2; a product build without the
  statistics saves the default more); `Scheduler::gc` outside
  `ObjectHeap::gc` (target selection, suspending and resuming, the cross-process barrier)
  is longer: +0.69 s (service20x2 +0.54, alloc20x3 +0.16).
- **(d) scheduling**: `run_process` outside `Interpreter::run` (a process
  waiting for another's collection to complete, `wait_for_any_gc_to_
  complete`): +0.45 s in service20x2, +2.9 s summed over both cores in
  alloc20x3 (overlapping the collector on the other core).
- **(e) code placement**: code-fetch stall samples (one per 1,021 stall
  cycles) +15 % over the six workloads (+251 k samples, +256 Mcyc in one
  round): the proved collector and its glue +275 k (`collect_ip`,
  `collect_minor`, `TwoSpaceHeap::collect`, `trace_ip`,
  `toit_gc_collect_minor`, mark helpers; inside the statistic) against the
  C++ scavenger's -122 k; the allocation slow path about +140 k
  (`copying_allocate_slow` 63 k, `clear_mark_bits_for_chunk` 14 k,
  `rust_gen_young_taken` 17 k, `new_space_used` 12 k, `rust_gen_young_
  pages`, `size`, `allocate_raw`, `max_external_allocation`; outside the
  statistic) against the C++ `TwoSpaceHeap::allocate`'s -25 k; and mutator
  functions in both directions (`x_compare_mixed` of the core +79 k,
  `primitive_smi_to_string_base_10` -87 k, `primitive_blit` -50 k).
- **(f) heap layout**: the heap is internal RAM (not cached); the
  interpreter's DATA stalls (flash rodata and program images) are +3.7 %
  in `run_loop` and +2.7 % over everything: small.

So the remaining systematic gap is service20x2 (+2.2 s: half collector
cycles, half the page refills inside its message primitives, cross-process
suspension and waits), balanced in the six workloads by dl30 and dl60
(-1.8 s of collector cycles); everything else is placement, in both
directions.

## 72. The cheap fix: the proved modes' hot code pinned [measured]

Kconfig `TOIT_SANDBOX_RUST_GC_PIN` (existing, default off; experiment
builds only) places the `f2g:` entries of `hot_flash_functions.txt` (the
proved collector's crate, its entries and the glue's collection and
allocation paths) in a section of their own after the hot flash code
(`.flash.toit_hot_gc`, 23.5 KB). a9148f940 adds the allocation slow
path's callees and the glue's static helpers that the stall samples found
unpinned (section 71 (e)); the default firmware is unchanged (section 69).

| e2, 3 runs | GC Mcyc six (x default) | service20x2 GC | gc-worker GC | wall s six | alloc30 / alloc20x3 wall |
|---|---|---|---|---|---|
| A1h512 | 1,540 (0.99) | 410 (2.20) | 622 | 46.51 (+0.0 %) | 10.75 / 10.87 |
| A1h512 + PIN (the list before a9148f940; 23.5 KB pinned) | 1,564 (1.01) | 391 (2.10) | 572 | 47.39 (+1.9 %) | 11.29 / 11.28 |
| A1h512 + PIN with a9148f940 (`pin2`; 26.1 KB pinned) | **1,470 (0.95)** | 380 (2.04) | 583 | 47.43 (+2.0 %) | 11.49 / 11.57 |

(service20x2's collector cycles vary from run to run with the three
processes' timing: 180-401 Mcyc in the PIN runs, 312-379 in `pin2`'s.)

Pinning the collector and its glue as they were (the existing option)
changes nothing in GC cycles; with the allocation slow path and the
static helpers added (a9148f940) the GC cycles fall by 5 % (dl30, dl60,
alloc30 -4-6 %, steady40 -17 %, alloc20x3 -4 %). In both builds the
pinned group moves every unpinned function by 23.5-26.1 KB, and the
mutator runs 0.9-1.0 s slower in alloc30 and alloc20x3 at this layout
(`logs/gapwall-f2st-pin*.md`: "the rest" +0.4 / +0.15 s there against
-0.37 / -0.64 s without the pin): a placement exchange of the kind of
section 71 (3)? Over the three code layouts of section 71 (`pin2` with
the same `PAD` shifts, e1, 2 runs each): 47.43 / 47.53 / 47.71 s (mean
47.56) against A1h512's 46.51 / 46.35 / 48.23 (47.03) and the default's
47.15; GC cycles 0.95 / 0.95 / 0.98x. So the cost is not one layout's:
pinned, the collector's 26 KB sit at fixed addresses whose cache sets
are the hot group's (every 16 KB of the 50 KB hot group, the mutator's
pinned code), and each collection evicts the same mutator lines; unpinned
it lands on sets that change with the layout [inferred: consistent with
the numbers, not isolated]. Not adopted: -2 to -5 % GC cycles for +1.1 %
wall over three layouts. The list change stays (it acts only with the
option). The direction that remains is the collector's code in a place
that shares no sets with the hot group (IRAM, stage 6: +12.4 KB of heap
lost; or flash placed against the hot group's sets), linker work.

## 73. Soaks and the ESP32-C6 [measured]

**Soaks** (15 minutes, `gendrv-soak.toit`, e2; `scripts/soaksum.sh`):

| soak | rounds | workloads | failed (not dl90) | dl90 out of memory | restarts, crashes | GC Mcyc | longest kcyc | least free at a collection KB | free after a round KB |
|---|---:|---:|---|---:|---|---:|---:|---:|---|
| **A1h512** | 14 | 135 | 3 (dl60 2, alloc20x3 1) | 14 | 0, 0 | 38,863 | 6,107 (25.4 ms) | 1.8 | 106 -> 81 |
| default `f2st` (same day, e2) | 15 | 144 | 4 (dl60) | 16 | 0, 0 | 32,849 | 3,900 (16.3 ms) | 0.0 | 115 -> 86 |
| (stage 11: A1h) | 14 | | 1 (dl60) | 14 | 0, 0 | 42,926 | | 1.9 | 106 -> 77 |

No restart, panic, Guru Meditation or stack overflow. alloc20x3 ran out of
memory once (round 13: a stack growth of one of its three processes), not
seen in earlier soaks; dl60 twice.

**ESP32-C6** (`...5959032636`, `gendrv-c6`, ballast to 128 KB free,
2 runs each; erased at the end):

| | default `f2st` | A1h512 |
|---|---|---|
| GC Mcyc six (x) | 861 | **625 (0.73)** |
| wall s six | 45.40-45.42 | 45.48-45.51 (+0.2 %) |
| longest ms (six / all) | 9.9 / 13.8 | 12.9 / 18.0 (1.30x) |
| least free at a collection KB | 13.7 | 16.6 |
| sum of peaks KB | 428 | 652 |
| dl60 / dl90 completed (of 2) | 2 / 0 | 2 / 2 |
| toit.bin B | 1,599,184 | 1,631,200 |

## 74. Standing, what remains, boards [measured, plan]

**Standing against the default firmware** (classic ESP32, fixed image
placement; the default with the statistics): GC cycles 0.99-1.01x
(C6 0.73x), wall time +0.0 % (C6 +0.2 %; -1.4 to +0.5 % over the
three code layouts of section 71), longest collection 25.1-25.4 ms against 16.2-16.5 (1.5x;
C6 1.3x), free at the driver's start 103.5 against 107.9 KB, least free at
a collection 1.6-2.5 against 5.9 KB, the workloads' peaks +190-200 KB,
dl90 completes (the default never), firmware +32.0 KB, no extra IRAM.

**What remains, by size** (estimates):
1. *The longest pause* (25 ms against 16.5; every longest collection is a
   compaction of a full dl90 heap): proof work on the full collection's
   speed (the trace's rescans, a cheaper compaction) or a sweep / an
   evacuation where a compaction runs now (policy). *Proof, weeks; or
   policy, days + review.*
2. *service20x2, +2.2 s* (section 71): its full collections (2.2x the
   default's GC cycles, varying from run to run) and the page refills
   in its message primitives, plus cross-process waits. Sub-page promotion
   (stage 11, 4-6 agent-weeks) cuts its old-space growth; a cheaper page
   refill (keep the young space's pages instead of returning them to the
   system, or refill several pages at once) is glue. *Proof (promotion) /
   glue (refill, days).*
3. *Memory*: peaks +190 KB, start -4.3 KB, least free at a collection
   2 KB lower (A7's product risk: no WiFi/BLE in these runs). *Policy +
   proof (promotion); a run with WiFi, TLS and a sandbox under pressure
   before any product use.*
4. *Code placement* (section 71 (3), 72): every code-size change moves
   alloc30 / alloc20x3 by up to 1 s, the default firmware's too; the
   collector pinned with its allocation path is -5 % GC cycles, but its
   26 KB share the hot group's cache sets (+1.1 % wall over three layouts).
   Pinning the mutator's hot unpinned functions (`x_compare_mixed`,
   `byte_array_new`, `ensure_room_all`, found here) for every firmware, or
   a pinned group for the collector that leaves the others' addresses
   alone (placed after all unpinned code), is linker work for the main
   line. *Linker, days.*
5. *The device configuration as the default collector*: the minor,
   sweeping and evacuating collections out of the experiment option (the
   texts' scope), the model-checker jobs' device variants, the review's
   wording (A1-A5, another engineer), and the slow-tier jobs of section 62.
   *Texts / glue / checks.*

**Proved, unproved** (unchanged in kind by this stage): the collector's
entries and the 512-entry mark stack are proved (check.sh); the hand-off
protocol (section 59: three proof plans, about two days), the bound rule
and the tails setting (policy: model-checked properties, section 67), the
glue's page refill and the hot-list placement (no statement: performance)
are not proved; each unproved part has its plan in sections 59 and 67.

**Measurement only, never committed**: `scripts/hpx.patch`, the PAD
builds, the hpt/hp firmware (Kconfig options set in measurement builds
only).

**Boards and coordination.** e1, e2 (classic ESP32) and the C6
`...5959032636`, each capture under an `~/tmp/esp32-use` lease as owner
`agent2` (claimed per capture, renewed every 2 minutes by a heartbeat tied
to a marker file, released at the capture's end; no renewal failed), with
the started / still / finished lines in `~/tmp/esp32-use2.txt`.
`~/tmp/esp32-use1.txt` (the other agent) showed no board use today (its
last line is of 2026-12-16). `guard.sh` (allow-list, chip type, MAC)
before every flash; a full erase before every flash; no WiFi, no BLE, no
flash read or dump. Left erased (erase-flash, no read): the C6 at 14:23,
e2 at 14:51, e1 at 15:02 UTC; no lease held at the end. The USB-JTAG C6,
the ESP32-H2, the CH340 device and the FTDI probe were not touched.

## 75. Stage 14: split promotion on the boards; method [measured]

Branch `gc/split-promotion` (from `gc/device-combined`, with
`gc/dense-promotion`'s proof `gpart.rs`; verified/gc/DENSE.md section 10).
The proved minor collection compacts its survivors into a prefix of the
young pages and promoted every kept page, the last, partly filled one too:
promoted pages were 57-60 % full on average in dl30/dl60 (old-space growth
1.67-1.74x the promoted bytes). Split promotion (`TOIT_SANDBOX_GC_SPLIT=X`):
when aging does not keep the page and the last kept page is filled below X
%, the other kept pages are promoted (every card byte set) and the last one
stays young.

Configurations (`fw-gen.sh` strings, the `%X` suffix adds
`TOIT_SANDBOX_GC_SPLIT=X`): default `f2st` (the C++ collector with the GC
statistics); A1h512 = `x-me-y0a25+ms.fs.pd.m512@ysTkuF1h` (X = 0); X = 25,
50, 100. Built from an empty tree from 648409feb with the image-placement
commits (`placement.patch`, programs at the fixed 5 KB placement); every
binary's version string and environment string checked before use (C6:
cde75f127, the same sources). The glue changed after these builds only by
the review's B1/B3 (67321b990: the cap at 50, which X = 100 measures the
reason for, and an equivalent flag test). gendrv, classic ESP32 **e1 only**
(e2 was not connected): **4 runs per configuration**, interleaved (run 1
of every configuration, then run 2, ...), each after a full erase and a
flash; then a 15-minute soak of the chosen X on e1; the ESP32-C6
(`...5959032636`, `gendrv-c6`) 2 runs each of f2st, X = 25, 50, 100.
Scripts and logs: `opentoit-sandbox-artifacts/gc-dense-promotion/`
(`logs/tables-split.md`; `scripts/gensum.sh`: GCGEN2 promotion per
workload; `scripts/minorcost.sh`: minor-collection phases per
collection). The fill of promoted pages is the promoted bytes over the
promoted pages' 4 KB (GCGEN2); the per-position fill of DENSE.md 10.1
(`fill.patch`) is A1h512's, one run (the patch hooks the full promotion
only, so it does not see the split's promotions).

## 76. Classic ESP32: the split against the default firmware [measured]

e1, medians of 4 runs (`logs/tables-split.md`):

| | default `f2st` | A1h512 (X = 0) | **X = 25** | X = 50 | X = 100 |
|---|---|---|---|---|---|
| GC Mcyc, six trusted (x default) | 1,560 | 1,571 (1.01) | **1,638 (1.05)** | 1,870 (1.20) | 3,306 (2.12) |
| per workload: dl30 / dl60 | 331 / 410 | 150 / 242 | 186 / 214 | 200 / 239 | 188 / 209 |
| alloc30 / steady40 | 195 / 29 | 201 / 42 | 244 / 43 | 265 / 44 | 898 / 80 |
| alloc20x3 / service20x2 | 408 / 188 | 526 / 410 | 542 / 409 | 718 / 404 | 1,160 / 770 |
| gc-strings / gc-worker (sandboxed) | 38 / 428 | 59 / 640 | 59 / 641 | 58 / 644 | 60 / 624 |
| wall s, six trusted (median; 4 runs) | 46.44 (46.37-46.65) | 48.11 (47.99-48.26) | **48.58 (48.55-48.67)** | 50.33 (50.25-51.75) | 60.16 (59.08-62.46) |
| longest collection ms (six / all) | 12.2 / 16.5 | 18.3 / 25.2 | 17.9 / 25.0 | 30.7 / 30.7 | 17.9 / 25.2 |
| free at the driver's start KB | 107.9 | 103.5 | 103.4 | 103.4 | 102.3 |
| least free at a collection KB (min of 4) | 4.1 | 1.2 | 2.1 | 2.2 | 2.8 |
| **sum of the six workloads' peaks KB** | **428** | **624** | **584** | 552 | 536 |
| peaks dl30 / dl60 / alloc30 / steady40 / alloc20x3 / service20x2 | 96 / 96 / 28 / 44 / 76 / 88 | 108 / 116 / 48 / 52 / 132 / 168 | 92 / 116 / 48 / 52 / 132 / 144 | 80 / 112 / 44 / 52 / 124 / 140 | 108 / 116 / 28 / 48 / 104 / 132 |
| dl60 / dl90 completed (of 4) | 4 / 0 | 4 / 4 | 4 / 4 | **4 / 0** | 4 / 4 |
| old-space growth per promoted byte, dl30 / dl60 / service20x2 | | 1.74 / 1.67 / 1.35 | **1.17 / 1.16 / 1.29** | 1.09 / 1.10 / 1.24 | 1.06 / 1.04 / 1.18 |
| fill of the promoted pages, same | | 57 / 60 / 74 % | **85 / 86 / 77 %** | 92 / 91 / 81 % | 94 / 96 / 85 % |
| old pages promoted per run, dl30 / dl60 | | 417 / 372 | 338 / 233 | 312 / 256 | 234 / 188 |
| minor collections per run, dl30 / alloc30 / alloc20x3 / service20x2 | (scavenges 1,665 / - / 2,540 / 675) | 238 / 681 / 616 / 232 | 305 / 828 / 730 / 233 | 356 / 861 / 1,729 / 372 | 353 / 2,240 / 2,479 / 818 |
| splits per run, dl30 / dl60 / alloc30 / service20x2 | | 0 | 193 / 120 / 0 / 18 | 276 / 153 / 233 / 108 | 338 / 234 / 2,240 / 886 |
| toit.bin B | 1,467,600 | 1,501,392 | 1,501,408 | 1,501,408 | 1,501,408 |

(Minor collections per run: GCPH counts over 4 runs / 4; the alloc20x3 and
service20x2 GCGEN2 sums drop the lines the other core printed into.
alloc20x3's growth per promoted byte is not shown: one garbled line per run
skews its small promoted total. Full collections by reason per run, dl30:
A1h512 49 (limit 32, page 5, fallback 11), X = 25 49 (limit 21, page 23,
fallback 4); dl60 48 / 47 (page 39 / 26, fallback 6 / 18).)

**The memory gap.** Against the default firmware, the sum of the peaks is
+196 KB with A1h512 (this build; stage 12: +190-200) and **+156 KB with X =
25**: the split closes 40 KB of it (20 %); X = 50 closes 72 KB (37 %) and
X = 100 88 KB (45 %). What it removes is what it targets: the promoted
pages' free tails. dl30's old-space growth per promoted byte falls from
1.74 to 1.17 (X = 25) and 1.09 (X = 50), its promoted pages from 417 to
338 / 312 per run, its peak from 108 KB to 92 / 80 KB (the default: 96).
**The rest of the gap is not promotion waste**: alloc20x3 (+56 KB), the
alloc30 / steady40 pair (+28 KB) and dl60 (+20 KB) promote almost nothing
or full pages, and keep their peaks with any X; their excess is the young
space (each process's 2-4 pages, the 8 KB minimum, the pages aging keeps)
and the old pages' tails between full collections. service20x2 (+56-80 KB,
it varies from run to run with the three processes' timing) splits rarely
at 25 % (18 of 233 minor collections: its last kept pages are 62 % full)
and its inner pages carry a 12 % next-fit waste (DENSE.md 10.1).

**The cost.** The split's per-collection cost is small; the minor
collections become MORE frequent. Per minor collection (`minorcost.sh`,
kcyc, 4 runs; A1h512 -> X = 25): dl30 364.5 -> 363.0, dl60 390 -> 406,
alloc30 297 -> 300, alloc20x3 422 -> 423, service20x2 613 -> 632; of that
the glue's table phase (the slot buffer's zeroing of `room` words is in
it) 15.9-50.4 -> 17.0-52.5 (+0-2 kcyc), the proved call (card scan with
the promoted pages' set cards, the re-traced young page, places, update,
slide) +0-8 kcyc (0-3 %), the page list and cards -3 to +5 kcyc. The
number of minor collections: dl30 +28 %, alloc30 +22 %, alloc20x3 +19 %,
service20x2 +0 %: the page kept young holds a part of the young space
(the young-space rule counts its words), so the next minor collection
comes sooner, and its survivors are traced and copied again until a page
fills. That is the "re-trace of the young tail page": +4 % GC cycles at X
= 25 (1.05x against A1h512's 1.01x), +19 % at X = 50 (alloc20x3: 2.8x the
minor collections), and at X = 100 single pages kept young at any fill
(alloc30: 2,240 minor collections per run against 681, each a page kept
young that cannot take the next allocation) double the GC cycles; hence
the cap at 50 (review B1). A precise card pass for the promoted pages
(DENSE.md stage D2: set only the cards of objects that refer to the page
kept young) would save part of the card scan inside the call, which is
within the 0-3 % above: not visible in this measurement.

**Wall time** moves with the GC cycles: X = 25 +1.0 % against A1h512
(+0.47 s), X = 50 +4.6 %, X = 100 +25 %. A1h512 itself is +3.6 % against
the default here (stage 12, another build: +0.0 %): this build's code size
(the split glue, +1 KB) moved the unpinned flash code (section 71: up to
1 s per workload in either firmware); X = 25 has A1h512's layout (16 B
more, the environment string).

**X = 50 loses dl90** in all four runs (out of memory in a primitive, 28
pages of the process, the system's largest free block 3 KB): at 90 KB of
live data a page kept young at up to half a page is room the full
collection at the limit no longer has, and the minor collections at the
limit (7 per run, against 95 with X = 0) promote nothing. X = 25 and X =
100 complete dl90 4/4 [measured; the mechanism inferred, not traced].

**Chosen: X = 25.** It removes most of the promoted pages' waste in the
workloads that promote (dl30/dl60 fill 85-86 % against 57-60 %), the peaks
-40 KB, the least free memory at a collection 2.1 against 1.2 KB, dl90
still completes, the longest collection unchanged, for +4 % GC cycles and
+1.0 % wall time. X = 50 buys another 32 KB of peaks for +15 % GC cycles,
a 30.7 ms longest collection and dl90. The experimental build's Kconfig
default is now `TOIT_SANDBOX_GC_SPLIT=25` (2e74761b0): the measured
configuration is the default experimental build.

## 77. What remains of the memory gap [measured, estimate]

1. *The inner pages' next-fit waste* (5 % in dl30/dl60, 12 % in
   service20x2; DENSE.md 10.1): `places` assigns the survivors in address
   order to the first page with room from the current one on (next fit);
   an object that does not fit the current page's rest (dl's 2 KB
   arraylets: up to 496 words) starts the next page and the rest stays
   empty. Removing it needs a placement that back-fills an earlier page's
   rest with later, smaller survivors (first fit over the kept pages'
   tails), which breaks the address-order property the slide and the
   proofs of `places` rely on (objects move only downwards, in order):
   a change of the proved `places`/`slide` pair and their theorems
   (*proof, weeks*); or full collections that compact the promoted pages
   (they do already, at the limit). Not glue.
2. *The young space* (alloc20x3, alloc30/steady40, part of service20x2:
   about 100 of the remaining 156 KB): each process's young space of 2-4
   pages (8 KB minimum) plus a page aging or the split keeps young.
   Smaller minimum young spaces or not counting the kept page into the
   young budget trade GC cycles against memory (*policy, days*).
3. *service20x2's tails* between full collections (the bound rule keeps
   trusted heaps' sweep tails, section 67; A7's product risk).

## 78. Soak, ESP32-C6, checks, boards [measured, checked]

**Soak** (15 minutes, `gendrv-soak.toit`, e1, X = 25; `scripts/soaksum.sh`;
the earlier rows are section 73's, e2):

| soak | rounds | workloads | failed (not dl90) | dl90 out of memory | restarts, crashes | GC Mcyc | longest kcyc | least free at a collection KB | free after a round KB |
|---|---:|---:|---|---:|---|---:|---:|---:|---|
| **X = 25** (e1) | 14 | 135 | 1 (dl60) | 14 | 0, 0 | 40,424 | 7,011 (29.2 ms) | 2.1 | 106 -> 77 |
| A1h512 (stage 12, e2) | 14 | 135 | 3 (dl60 2, alloc20x3 1) | 14 | 0, 0 | 38,863 | 6,107 (25.4 ms) | 1.8 | 106 -> 81 |
| default `f2st` (stage 12, e2) | 15 | 144 | 4 (dl60) | 16 | 0, 0 | 32,849 | 3,900 (16.3 ms) | 0.0 | 115 -> 86 |

No restart, panic, Guru Meditation or stack overflow (one boot, 0 system
out-of-memory restarts). The longest collection of the soak, 29.2 ms, is
longer than in the gendrv runs (25.0 ms) and than A1h512's soak; one soak
each, on different boards, so not attributed.


**ESP32-C6** (`...5959032636`, `gendrv-c6`, ballast to 128 KB free, 2 runs
each; X = 0 not re-run: stage 12's A1h512 625 Mcyc, peaks 652 KB):

| | default `f2st` | **X = 25** | X = 50 | X = 100 |
|---|---|---|---|---|
| GC Mcyc six (x) | 860 | **636 (0.74)** | 733 (0.85) | 1,574 (1.83) |
| wall s six (per run) | 45.39 / 45.44 | 45.63 / 45.94 (+0.8 %) | 47.90 / 46.79 | 58.03 / 56.45 |
| longest ms (six / all; 160 MHz) | 14.9 / 20.8 | 19.7 / 26.9 | 20.0 / 27.3 | 18.9 / 27.0 |
| least free at a collection KB | 13.7 | 17.8 | 16.5 | 16.5 |
| sum of peaks KB | 432 | 648 | 600 | 504 |
| dl60 / dl90 completed (of 2) | 2 / 0 | 2 / 2 | 2 / 2 | 2 / 2 |
| toit.bin B | 1,599,184 | 1,632,192 | 1,632,192 | 1,632,192 |

On the C6 X = 25 is at stage 12's A1h512 (0.74 against 0.73x, peaks 648
against 652 KB); X = 50 completes dl90 there (its heap has 128 KB free).

**Default builds** unchanged: the default firmware f2 of 648409feb and of
2e74761b0 (each with the placement commits, empty trees): 16 of 17 loaded
sections identical, `.flash.appdesc` differs (the git-describe string;
`logs/cmp-loaded-final.log`); the default device staticlib (`cmpcode.sh`,
xtensa-esp32 and thumbv7m, separate build directories) against
gc/device-combined ae4282088: identical after normalization
(`logs/cmpcode-final.log`). The split is compiled only with
`TOIT_SANDBOX_RUST_GC_GEN`; the Kconfig default changed only under
`TOIT_SANDBOX_RUST_GC_EXPERIMENT`.

**Checks** (logs named by the commit in the artifacts directory): the
review's mutants and properties (DENSE.md 10.2) at d57792ef4: fast tier
with mutants of `gen-glue` (the split families included), `gc-rebuild`,
`heap-quota-rust-gen`: failures 0, no verdict 0 each;
`device-mc-check.sh`, `mc-pitfall-check.sh`, `counter-access-check.sh`,
`render.sh --check` ok, epoch 1a26eb71 recorded; `mutation-check.sh` no
coverage gap (its 85 problems: kills of other families' mutants not run in
this checkout, none of the split families'). Host ctests at 2e74761b0
(the cap at 50) with X = 25, aging 25, verify mode: the sandbox set
232/232 in rust-minor-evacuate-all and rust-minor-sweep-all, minor-test
32/32 (the two new X = 30 tests included).


**Boards and coordination.** e1 and the C6 `...5959032636` only (e2 and
the USB-JTAG C6 were not connected), each capture under an
`~/tmp/esp32-use` lease as owner `agent2-split` (claimed per capture,
renewed every 2 minutes by a heartbeat tied to a marker file, released at
the capture's end), with the started / still / finished lines in
`~/tmp/esp32-use2.txt`; `guard.sh` (allow-list, chip type, MAC) before
every flash; a full erase before every flash; no WiFi, no BLE, no flash
read. Left erased (erase-flash under the lease, chip and MAC
checked, no read): the C6 at 13:45 UTC, e1 at 14:34 UTC; no lease held at
the end. `~/tmp/esp32-use1.txt` (the other agent) showed no board use
today (its last line is of 2026-12-16). The other attached serial devices
were not touched.

