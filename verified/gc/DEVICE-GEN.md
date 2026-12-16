# The proved generational modes on a device (measurement)

Branch `gc/gen-device` (from `gc/aging-proofs` a789d2578; a SIDE branch,
everything trusted here is PROPOSED; nothing reaches the main line).
Durable copy, scripts, programs and logs:
`opentoit-sandbox-artifacts/gc-gen-device/`. No proof, theorem, assumption
text or model-checker harness changed.

RESULTS: section 3 (filled in below).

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
