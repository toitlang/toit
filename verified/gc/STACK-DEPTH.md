# How much stack a collection needs, per thread (devices)

Branch `gc/stack-depth` (from `gc/mark-stack-256` 35236a30e), a SIDE,
MEASUREMENT branch: no source change is committed here. Scripts, logs and
tables: `opentoit-sandbox-artifacts/gc-stack-depth/` (`README.md` there).
Configurations: the default C++ collector (`f2`), the proved compacting
collector for every process (`f2rgcall`, the main line's
`TOIT_SANDBOX_RUST_GC` + `_ALL`), and DEVICE-GEN.md's experimental
configurations A (`me-y0a25+ms.fs.pd`: mark-scan, fused-slide, page-bounds,
64-entry mark stack) and C (`me-y0a25+all6.m512`: the six features and
`mark-stack-512`), both without statistics (`xn-`).

**Stage 10** (section 8, branch `gc/off-thread`): the collections of the
threads that are not scheduler threads are handed to a scheduler thread;
the BLE, TLS, pairing and foreign-task paths need about 0.6-0.85 KB of
waiting instead of the collection, whatever the collector.

## 1. Threads that collect [read in the code]

Every collection goes through `Scheduler::gc` (or `collect_idle_for_floor`)
and `ObjectHeap::gc` on the thread that asks for it. With `try_hard` (every
caller below except the interpreter's first attempt) it collects every idle
or preempted process on that thread.

| caller | thread | stack (where set) | condition |
|---|---|---:|---|
| `Interpreter::gc` (allocation failure, the primitive retry loop, the sandbox floor's cross-process request), `collect_idle_for_floor` (`primitive_core.cc`, message quota), `ExternalSystemMessageHandler::collect_garbage` | scheduler threads (`Toit`; one on the C6, two on the ESP32) | 8,192 (`Scheduler::start_thread`) | any allocation pressure |
| `BleCallbackScope::gc` (scan report `_on_discovery`, GATT discovery `create_service` / `create_characteristic` / `get_or_create_descriptor`, `update_subscription_status`) | NimBLE host (`BLE`, a Toit `Thread`) | 4,096 (`CONFIG_NIMBLE_TASK_STACK_SIZE`, `toolchains/*/sdkconfig`) | a `malloc` in the callback fails |
| mbedTLS allocation hook `tagging_mbedtls_calloc` (`src/resources/tls.cc`) during a handshake | TLS (`TlsEventSource`, a Toit `Thread`) | 5,120 (`spawn(5 * KB)`, `src/event_sources/tls.cc`) | an mbedTLS `calloc` fails |
| the same hook under NimBLE's ECDH (`ble_sm_alg_gen_dhkey`, LE Secure Connections pairing; `CONFIG_BT_NIMBLE_CRYPTO_STACK_MBEDTLS=y`) | NimBLE host | 4,096 | the hook is global once a TLS connection installed it (`mbedtls_platform_set_calloc_free`), and the ECDH `calloc` fails |
| the same hook from the WiFi supplicant (`CONFIG_ESP_WIFI_MBEDTLS_CRYPTO=y`), `toit_gc()` / `toit_malloc` / the OOM retry of `toit_msg_*` from external C code | any FreeRTOS task | the task's | see section 5: these abort before collecting |

Not collecting: the LwIP thread (Toit's TCP/UDP) and the other event
sources; the system-heap failure callback (`heap_caps_register_failed_alloc_callback`,
`verifier_v2.cc`) only counts.

## 2. Static depth [static: disassembly; checked against -fstack-usage]

Method (`scripts/callgraph.awk`, `depth.awk`, `analyze.sh`, `paths.sh`):
frame sizes and call edges from `objdump -d` of the firmware ELF (RISC-V
`addi sp,sp,-N`; Xtensa `entry a1,N`, far calls through `l32r` literals
resolved), so inlining, LTO and the Rust staticlib are covered alike. The
frames equal GCC's `-fstack-usage` for every Toit function (C6: 1,571 of
1,571; ESP32: 1,633 of 1,633; all C/C++: 5,918 of 5,920 and 6,396 of
6,399). Indirect calls are resolved conservatively by rules (`gc.rules`:
every collector-side virtual call may reach every visitor / callback;
`nimble.rules`, `tls.rules`), which makes the trees upper bounds (some
combined paths are infeasible); failure paths (`FATAL`, `abort`) are cut.
Neither marker recurses: the C++ marker has an explicit `MarkingStack` (128
entries in `perform_garbage_collection`'s frame), the proved one a bounded
mark stack in `trace_ip`'s frame.

Depth below `Scheduler::gc` (its frame included), bytes:

| target | config | Scheduler::gc | C++ collector alone | glue to Rust entry | Rust `collect()` | Rust `collect_minor()` | largest frames |
|---|---|---:|---:|---:|---:|---:|---|
| C6 | C++ (`f2`) | 1,504 | 1,504 | | | | `perform_garbage_collection` 592 (marking stack), `allocate_chunk` 256 |
| C6 | compacting (`f2rgcall`) | 1,520 | 1,520 | 304 | 896 | | `toit_gc_collect_inplace` 496 (64-entry mark stack inlined), 592 |
| C6 | A | 2,032 | 1,520 | 448 | 1,584 | 1,264 | `toit_gc_collect_evacuate` 736, `trace_ip` 384 |
| C6 | C | **3,824** | 1,520 | 448 | 3,376 | 3,072 | **`trace_ip` 2,176**, `toit_gc_collect_evacuate` 736 |
| ESP32 | C++ (`f2`) | 2,064 | 2,064 | | | | 592, `allocate_chunk` 240 |
| ESP32 | compacting | 1,504 | 1,280 | 304 | 1,200 | | `toit_gc_collect_inplace` 576 |
| ESP32 | A | 2,224 | 2,000 | 464 | 1,760 | 1,488 | `toit_gc_collect_evacuate` 816, `trace_ip` 432 |
| ESP32 | C | **4,016** | 2,000 | 464 | 3,552 | 3,296 | **`trace_ip` 2,224**, 816 |
| C6 | upstream master | 1,488 (1,680 with the allocator's error log) | | | | | 592 |
| ESP32 | upstream master | 2,016 (2,416) | | | | | 592 |

The C++ worst path is a scavenge that promotes into a fresh old-space chunk
(system allocator below `allocate_chunk`); the mark-compact alone is about
1.0 KB. Callers' depth at the entry of `Scheduler::gc` (bytes, from the
thread's entry function; `logs/paths-*.txt`):

| path | C6 | ESP32 |
|---|---:|---:|
| scheduler thread (interpreter, primitive) | 1,760 measured (8,192 - least free at entry 6,432) | not measured |
| BLE scan report (`on_discovery`) | 432 measured; static 1,376 | static 1,600 |
| any BLE callback (GAP, GATT discovery, subscription; conservative) | 1,408 | 1,600 |
| BLE pairing ECDH -> mbedTLS hook (host loop 256-640, ECDH 2,000 / 1,296, hook) | 2,304 | 1,728 |
| TLS handshake -> mbedTLS hook (certificate callback `toit_tls_find_root` 896 / 880, bignum) | 2,800 | 2,640 |

Plus an interrupt's frame on the task stack: 160 B (C6, `RV_STK_FRMSZ`),
about 250 B (ESP32, `XT_STK_FRMSZ`).

## 3. Measured on the ESP32-C6 [measured]

Measurement patch `scripts/stk.patch` (never committed): every collection
entry paints the task's free stack below its frame and finds the deepest
byte written afterwards; a 12 KB task `gcstk` calls `toit_gc()` every 1.5 s;
the BLE scan callbacks force `BleCallbackScope::gc` (at most every 400 ms;
the same frame as the OOM branch). Workload: `progs/gendrv/stkdrv-c6.toit`
(DEVICE-GEN.md's gendrv-c6 workloads plus a passive BLE scan loop; no
connection, no pairing, no WiFi). One run per configuration, three for C
(`logs/measured.md`); the rig's classic ESP32 boards were absent.

| config | thread | stack | deepest collection | free at its entry | least free | faults |
|---|---|---:|---:|---:|---:|---|
| C++ | scheduler | 8,192 | 1,168 | 6,576 | 5,408 | none |
| C++ | BLE | 4,096 | 1,168 | 3,664 | 2,496 | none |
| compacting | scheduler | 8,192 | 1,328 | 6,688 | 5,248 | none |
| compacting | BLE | 4,096 | 1,328 | 3,664 | 2,336 | none |
| A | scheduler | 8,192 | 2,112 | 6,688 | 4,576 | none |
| A | BLE | 4,096 | 1,776 | 3,664 | 1,888 | none |
| C | scheduler | 8,192 | 3,904 | 6,688 | 2,704-2,784 | none (3 runs) |
| C | BLE | 4,096 | 3,568 | 3,664 | **96** | none (3 runs) |

Measured depth = static + an interrupt frame at most (A 2,112 against
2,032 + 160; C 3,904 against 3,824 + 160): the static numbers hold.

## 4. Verdict (need = callers + collection + interrupt frame; margin = stack - need)

C6 (static collection depth; the scan path with the measured 432):

| thread (stack) | path | C++ | compacting | A | C |
|---|---|---:|---:|---:|---:|
| scheduler (8,192) | interpreter | 3,424 / 4,768 | 3,440 / 4,752 | 3,952 / 4,240 | 5,744 / 2,448 |
| BLE (4,096) | scan report | 2,096 / 2,000 | 2,112 / 1,984 | 2,624 / 1,472 | **4,416 / -320** |
| BLE (4,096) | any callback | 3,072 / 1,024 | 3,088 / 1,008 | 3,600 / 496 | **5,392 / -1,296** |
| BLE (4,096) | pairing, mbedTLS hook | 3,968 / **128** | 3,984 / **112** | **4,496 / -400** | **6,288 / -2,192** |
| TLS (5,120) | handshake, mbedTLS hook | 4,464 / 656 | 4,480 / 640 | 4,992 / **128** | **6,784 / -1,664** |

ESP32 (static; the scheduler thread is not measured: with the C6's caller
depth scaled by 1.3 it keeps more than 3 KB of 8 KB with C++, compacting
and A, and about 1.6 KB with C):

| thread (stack) | path | C++ | compacting | A | C |
|---|---|---:|---:|---:|---:|
| BLE (4,096) | any callback | 3,920 / **176** | 3,360 / 736 | 4,080 / **16** | **5,872 / -1,776** |
| BLE (4,096) | pairing, mbedTLS hook | 4,048 / **48** | 3,488 / 608 | **4,208 / -112** | **6,000 / -1,904** |
| TLS (5,120) | handshake, mbedTLS hook | 4,960 / **160** | 4,400 / 720 | 5,120 / **0** | **6,912 / -1,792** |

(need / margin, bytes.)

- **C cannot ship as is**: it overflows the BLE thread from any BLE
  callback that collects (measured: 96 bytes left on the C6 in a scan
  callback, in each of 3 runs, without a crash: an interrupt frame (160 B)
  arriving at that point, if none was counted already, overflows it), and
  the TLS thread. A overflows the pairing
  path (C6 by 400 bytes, ESP32 by 112) and keeps 0-130 bytes on the TLS
  path and (ESP32) in any BLE callback. Both need the collection moved off
  those threads (hand it to a scheduler thread), or, for C, about 2.2 KB
  more on the BLE thread and 1.8 KB more on the TLS thread plus a margin.
- **Main line and upstream, C++ collector and the proved compacting
  option: no overflow shown, but not excluded**: on the classic ESP32 the
  TLS and BLE pairing paths leave 50-180 bytes (C++), on the C6 the
  pairing path 110-130 bytes (both collectors); counting the allocator's
  error-log path (upstream), the ESP32 and C6 pairing paths and the ESP32
  TLS path are over. The paths need an mbedTLS allocation to fail during
  a handshake or LE Secure Connections pairing (the latter only after a
  TLS connection installed the hook). Upstream Toit has the same threads,
  stacks and hook (origin/master 4dbbc4252: `spawn(5 * KB)`,
  `CONFIG_NIMBLE_TASK_STACK_SIZE=4096`), so this is not caused by this
  project's changes.

**Fix** (smallest, clearly correct): TLS thread 5 KB -> 6 KB, NimBLE host
4,096 -> 5,120 bytes (`toolchains/{esp32,esp32c3,esp32c6,esp32s3}/sdkconfig`).
RAM +1 KB per thread while it exists; the default classic-ESP32 firmware
is unchanged in size (`toit.bin` 1,464,160 bytes before and after, loaded
sections identical in size). Margins then: C++ and compacting at least
1 KB everywhere, A at least 0.6 KB; C still overflows on the pairing and
TLS paths of both chips and in any BLE callback (C6 by 272, ESP32 by 752
bytes; the C6's scan path keeps 704). Branches (local, not pushed):
`fix/gc-off-thread-stack` 42997fc12 on `wip/collector-proofs`;
`upstream/gc-off-thread-stack` b163c1b83 on origin/master, PR text
`gc-stack-depth/pr-upstream-gc-off-thread-stack.md`.

## 5. Found on the way

- `toit_gc()` aborts ("fatal: thread must be present") when called from a
  FreeRTOS task that is not a Toit `Thread`: `Scheduler::gc` takes a
  `Locker`, which needs `Thread::current()` (measured: the first version of
  the `gcstk` task, `logs/c6-toit-gc-no-thread-fatal.txt`). So do
  `toit_malloc` / `toit_calloc` / `toit_realloc` and the OOM retries of
  `toit_msg_notify` / `toit_msg_request_*` when they collect, and the
  mbedTLS hook when mbedTLS allocates on another task (the WiFi
  supplicant) after a TLS connection and the allocation fails. Upstream
  has the same code. Not fixed here (a crash, not a stack question;
  candidates: `Thread::ensure_system_thread()` in `toit_gc`, or skip the
  collection without a Toit thread).
- `sandbox_gc_mode()` can print (`fprintf`) inside a collection (A, C
  builds; once per mode lookup).

## 6. What remains

- *Classic ESP32: measured on 2026-12-16, section 7 (C overflows the BLE
  task there).*
- The TLS and pairing paths are static only (no WiFi, no pairing).
- For C (or A) on the main line: hand off-thread collections to a
  scheduler thread (a request that a scheduler thread serves while the
  caller waits, as the cross-process collection already waits for
  preemption), or give the BLE and TLS threads about 6.5 / 7.5 KB.

## 7. Classic ESP32 [measured] (branch `gc/esp32-classic`)

Measured on a classic ESP32 (ESP32-D0WD-V3 rev v3.0, the CP2102N board
`...e682e471...`; DEVICE-GEN.md section 20) with section 3's method:
`stk-` builds of the same four configurations for `TARGET=esp32`
(`scripts/stk.patch`, unchanged: it has no target-specific part), the driver
`progs/gendrv/stkdrv-esp32.toit` (stkdrv-c6.toit without the ballast:
gendrv's workloads with the passive 300 ms BLE scan loop; no connection,
no pairing, no WiFi), one run per configuration, three for C.
Scripts and logs: `opentoit-sandbox-artifacts/gc-gen-device/classic/`
(`scripts/run-gen.sh`, `stksum.sh`; `logs/e1-stk-*.txt`, `logs/measured.md`).
The classic ESP32 has two scheduler threads (both `Toit`): both are
listed.

| config | thread | stack | deepest collection | free at its entry | least free | faults |
|---|---|---:|---:|---:|---:|---|
| C++ | scheduler 1 / 2 | 8,192 | 1,568 / 1,504 | 6,304 | 4,592 / 4,640 | none |
| C++ | BLE | 4,096 | 1,504 | 3,312 | 1,808 | none |
| compacting | scheduler 1 / 2 | 8,192 | 1,616 / 1,584 | 6,384 / 6,304 | 4,464 / 4,544 | none |
| compacting | BLE | 4,096 | 1,616 | 3,376 | 1,696 | none |
| A | scheduler 1 / 2 | 8,192 | 2,144 / 2,128 | 6,304 / 6,384 | 3,984 / 3,968 | none |
| A | BLE | 4,096 | 2,096 | 3,312 | **1,216** | none |
| C | BLE | 4,096 | | 3,312 (others) | **overflow** | `***ERROR*** A stack overflow in task BLE has been detected`, at the first scan callback that collects, in 3 of 3 runs (5 overflows: each a reset, the stop pattern ended the capture) |
| C | scheduler 1 / 2 (without BLE, 2 runs) | 8,192 | 3,984-4,128 | 6,304 / 6,384 | **2,080-2,256** | none |

(C's scheduler threads: the same `stk-` firmware with the driver without
the BLE scan, `progs/gendrv/gendrv.toit`, 2 runs,
`logs/e1-stk-xn-me-y0a25+all6.m512-gendrv-r[12].txt`; the `gcstk` task
calling `toit_gc()`: 3,888 deep.)

- **C overflows the NimBLE host task on the classic ESP32**, as section 4's
  static table predicted (any BLE callback: -1,776): measured, not only
  computed. On the C6 the same path kept 96 bytes. C cannot ship on a
  classic ESP32 without moving the collection off that thread (or about
  1-2 KB more stack for it). On the scheduler threads C keeps 2.1 KB of
  8 KB (C6: 2.7 KB).
- The other three keep 1.2-1.8 KB on the BLE task's scan path (A the
  least: 1,216 B; C6: 1,888) and 4.0-4.6 KB on the scheduler threads (C6:
  4.6-5.4 KB).
- Callers measured: the scan-report path enters `Scheduler::gc` with 3,312
  bytes free (784 bytes of callers, static 1,600: the static bound counts
  every BLE callback); the scheduler threads with 6,064-6,384 free (at most
  2,128 bytes of callers; the C6: 1,760, so the 1.3x scaling of section 4
  was conservative: 1.2x).
- Measured collection depth against the static depth below `Scheduler::gc`
  (section 2, ESP32 rows): C++ 1,568 (static 2,064: the static worst
  path, a scavenge promoting into a fresh old-space chunk, did not occur),
  compacting 1,616 (1,504 + an interrupt frame), A 2,144 (2,224), C 4,128 (4,016 + an interrupt frame): the
  static numbers hold as upper bounds (within one interrupt frame).
- FreeRTOS's own high-water mark (`hwm=` in the GCSTK lines) is not used:
  the measurement's repainting of the free stack erases its history.

Verdict for the classic ESP32 with the measured callers (need = callers +
static collection + 250 B interrupt frame; margin = stack - need, bytes):
scheduler threads (2,128 B of callers): C++ 3,750, compacting 4,310, A 3,590,
C 1,798 (measured 2,080); BLE scan path (784 B): C++ 998, compacting 1,558, A 838, **C -954**
(measured: overflow). The pairing and TLS paths stay static only (section
4's ESP32 table: A -112 / 0, C -1,904 / -1,792).

## 8. Collections handed to a scheduler thread [code, measured] (branch `gc/off-thread`, DEVICE-GEN.md stage 10)

Since stage 10 the callers of section 1 that are not scheduler threads no
longer collect on their own stacks: `BleCallbackScope::gc` (NimBLE host),
`tagging_mbedtls_calloc` on a VM thread that is not a scheduler thread (the
TLS thread; the NimBLE host under LE-SC pairing) and `toit_gc` (the C API's
allocation wrappers and OOM retries on a task of an external component)
call `Scheduler::gc_on_scheduler_thread()`: the request is posted, the idle
scheduler threads are woken and the processes on the busy ones preempted,
and a scheduler thread runs the same `gc(null, true, true)` from its loop
while the caller waits (bounded: taken within 1 s, finished within 3 s, or
the caller's allocation fails). On a scheduler thread (the interpreter, the
primitives, the external services' callbacks, the TLS primitives) nothing
changed. What still collects off a scheduler thread: `toit_gc` on a task
whose timed-wait resources cannot be allocated (`OS::prepare_timed_wait`
fails: it collects the idle processes in place, as before: the section 2
depths apply), and every path while no scheduler thread runs (boot, exit).
Design, deadlock analysis, timeout semantics:
`opentoit-sandbox-artifacts/gc-gen-device/off-thread/DESIGN.md`.

Measured with section 3's method (`scripts/stk.patch` adapted: the
requester's side of a hand-off is recorded too, tag 4, and a `GCHO` line
counts the hand-offs served, given up, and the longest wait; the `gcstk`
task is a plain FreeRTOS task without a Toit `Thread`, through
`ExternalThreadScope`, so it is the foreign-task path). "Before" = the same
firmware with `scripts/stknh.patch` (no hand-off: every caller collects in
place). One run each (C two); classic ESP32 e1/e2, C6 the USB-JTAG board;
`logs/measured-*.md`, `logs/tables-s10.md`. Least free stack during any
collection or hand-off of that task, bytes (deepest use below the entry in
parentheses):

| target | config | scheduler thread (8,192) | BLE (4,096) | foreign task gcstk (12,288) |
|---|---|---|---|---|
| ESP32 | C++, before | 4,576-4,672 (1,440-1,504) | 1,760-1,792 (1,584) | 10,512 (1,488) |
| ESP32 | C++, hand-off | 4,592-4,656 (1,472-1,488) | **2,768 (560)** | **11,426 (558)** |
| ESP32 | A, before | 3,744-3,984 (2,144-2,336) | 1,168-1,216 (2,128-2,176) | 9,824-9,840 (2,160-2,176) |
| ESP32 | A, hand-off | 3,904-3,968 (2,176-2,224) | **2,768 (560)** | **11,426 (558)** |
| ESP32 | A512, hand-off (2 runs, one a 15-min soak) | **1,920-2,192** (3,936-4,160) | 2,768 (560) | 11,426 (558) |
| ESP32 | C, hand-off (2 runs) | **2,096-2,128** (3,984-4,128) | 2,768 (560) | 11,424-11,426 (558-560) |
| C6 | C++, before | 5,408 (1,168) | 2,464 (1,200) | 10,944 (1,200) |
| C6 | C++, hand-off | 5,408 (1,168) | **3,071 (593)** | **11,660 (484)** |
| C6 | A, before | 4,496-4,560 (2,112) | 1,856 (1,808) | 10,336 (1,808) |
| C6 | A, hand-off | 4,576 (2,112) | **3,071 (593)** | **11,660 (484)** |
| C6 | A512, hand-off | 2,672 (3,904) | 3,071 (593) | 11,660 (484) |
| C6 | C, hand-off (2 runs + a 15-min soak) | 2,672-2,784 (3,904) | 3,071-3,087 (593) | 11,648 (496) |

No stack overflow, Guru Meditation or abort in any run. With the hand-off
the BLE task keeps 2.8 KB (ESP32) / 3.1 KB (C6) of its 4 KB whatever the
collector: the requester's wait path (Locker, condition wait) is 560-593
bytes, against 1.2-2.2 KB for a collection in place (C: 3.9 KB, which
overflowed the ESP32's BLE task in section 7). The foreign task needs
about 560 bytes instead of up to 2.2 KB (C: about 4 KB). The scheduler
threads carry the collections they serve (from the loop: entry free
7,792 bytes, 1.5 KB more than an interpreter's collection) and their
least free stack is unchanged by the hand-off; with the 512-entry mark
stack it is 1.9-2.2 KB (ESP32) and 2.7-2.8 KB (C6), as in sections 3 and 7.

Hand-offs (GCHO lines, the firmware with the counters): C6 stk runs 27-212
served each, none given up, the longest wait 43-500 ms; classic ESP32 A512
and C runs 156-185 served, none given up, the longest 1.0-2.0 s; the
15-minute soaks: classic ESP32 A512 with BLE (stksoak) 1,568 served, 0 given
up, longest 2.0 s (after e6bb5f500, DEVICE-GEN.md section 58: 2,736, 0, 1.04 s);
C6 C with BLE 986 served, **4 given up** (no scheduler
thread took the request within 1 s; the C6 has one scheduler thread: the
case where it waits in a BLE primitive for the BLE lock that the
requesting callback holds; the callbacks' allocations then fail, which the
forced collections of the measurement ignore). The waits of 1-2 s are
collections that waited their 1 s for a running process to stop (a
process blocked on a lock the requester holds), as the in-place collection
did before.

Static (section 2's method, `scripts/analyze.sh` on the classic ESP32
builds; rules unchanged): below `Scheduler::gc` 2,240 bytes (C++, with and
without the hand-off), 4,032 (A512 and C); `serve_gc_request` (the loop's
path) 2,272 / 4,064; the requester's wait path (`gc_on_scheduler_thread`
with `Scheduler::gc` cut) 848 bytes in the A512 build (the C++ build's
graph resolves an indirect call in the FreeRTOS lock path to a primitive
and gives 1,888: an infeasible path of the conservative rules).

Verdict: the margins of section 4 for the BLE, pairing, TLS and foreign
paths no longer depend on the collector: the collection's 1.5-4 KB become
about 0.6-0.85 KB of waiting. The pairing and TLS paths (static only, no
WiFi, no pairing here): need = callers + wait path + interrupt frame =
ESP32 1,728 + 848 + 250 = 2,826 of 4,096 (BLE pairing; before: C -1,904)
and 2,640 + 848 + 250 = 3,738 of 5,120 (TLS; before: C -1,792); C6
2,304 + 848 + 160 = 3,312 and 2,800 + 848 + 160 = 3,808. Every margin is
now at least 0.78 KB for every collector, so the "1 KB more stack" fix
of section 4 (branch `upstream/gc-off-thread-stack`) is not needed with
the hand-off.
