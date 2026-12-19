# Time, not only instructions: the proved collector against what the C++ collector actually does

Branch `gc/time-study` from `gc/page-lookup` ab71d1e0d (a SIDE branch: it
carries the then proposed (in force since 2026-12-19) sweeping and evacuating glue; hosts
only). Copy, scripts and logs: `opentoit-sandbox-artifacts/gc-time-study/`
(`scripts/`, `logs/`, `callgrind/`).

Tags as in PAUSE.md: **[measured]** (script and log named), **[proved]**
(Verus, 64 and 32 bits), **[estimate]**.

## 0. Short version

- **The yardstick was wrong in both directions** [measured, section 2].
  (a) The C++ collector's mark-sweeps all happen while the heap GROWS (at
  most 6.6 / 15.9 / 63.7 / 15.8 / 15.8 MB live on large 8 / 32 / 128,
  mixed 32 / 128); at the workloads' full live size its full collection is
  a COMPACTION (every workload but large 8). The "C++ mark-sweep" column
  of LOOKUP.md 9 / quiet-timings.md and EVACUATE.md 9.5.1 is the largest
  of those growth-phase mark-sweeps, set beside proved collections at 1.7x
  to 4.9x the live size. Hence "the proved sweep is 1.4-1.5x the C++
  mark-sweep in instructions, 5-6x on mixed 128": **an artifact**. At the
  SAME live size (the C++ forced to mark-sweep, `TOIT_GC_FORCE=s`) the
  proved sweep costs **0.85-0.93x the C++ mark-sweep's instructions and
  0.6-1.2x its cycles** (mixed 0.6x, large 0.8-1.2x); hog 2.1x (section
  3). (b) In the other direction, SWEEP.md 9.7 called the typical sweep
  "0.4-0.5x the C++ old-space collection's work": that compared it with the
  C++ COMPACTION. Against the C++ mark-sweep of the same heap it is
  0.85-0.93x, i.e. about even.
- **The C++ collector's typical collection is a scavenge**, not a
  mark-sweep: 4000-30000 per run, 66-87 % of its GC cycles (section 2).
  The "C++ gen" GC thread-CPU totals of quiet-timings.md (8 / 44 / 159 /
  92 / 183 / 194 ms) counted its old-space collections only; with the
  scavenges its GC costs 81 / 256 / 1039 / 467 / 1178 / 2521 ms per run
  (this machine, loaded). Against that the proved sweep policy's total GC
  is **5.8x / 2.8x / 1.41x / 0.99x / 0.87x / 0.59x in cycles** (large 8 /
  32 / 128, mixed 32 / 128, hog), not "1.4-13x": the remaining total-GC gap
  is the missing generational minor collection on the small and medium
  heaps (section 6, class c).
- **Instructions do not flatter the proved code** [measured, section 4]:
  at equal live size its IPC is the C++'s or higher (proved sweep 1.9-2.3,
  C++ mark-sweep 1.5-1.9 on large 128 / mixed; the proved trace has 30-200x
  fewer branch mispredicts). The "6.5 against 9.6-10.8 Minstr/ms" compared
  collections of different kinds and sizes. The proved trace is CHEAPER
  than the C++ mark at every size but hog (large 128: 185 against 283
  Mcycles; mixed 128: 120 against 233). The proved code loses where it
  does more work per object: the **sweep phase** (per marked object a
  header decode and a bitmap search: 75 against 26 Mcycles at large 128;
  on hog a chain of dependent header misses at IPC 0.15) and, on hog, the
  **trace's lookups of words outside the heap** (338 against 113 Minstr).
- **Mixed is not 5-6x** (section 5): the C++ mark-sweep that cost 72.6
  Minstr had 15.8 MB live; at the proved sweep's 77.3 MB the forced C++
  mark-sweep costs 386 Minstr / 262 Mcycles against the proved sweep's 359
  / 158. Nothing in the proved marker or sweep touches the words of
  pointer-free objects (callgrind and counters: section 5).
- **Implemented and proved: `mark-scan`** (host-only feature, section 7):
  `next_marked` by whole mark words (`trailing_zeros`) and a sweep that
  finds the next marked object from the bits alone, so successive header
  reads are independent. 887 verified (plain) / 881 (host) at both word
  sizes, nothing new in TRUSTED.toml, device library identical. Measured:
  the sweep phase **-18..-21 % cycles on large and mixed, -46 % on hog**
  (header misses now overlap; instructions -8..+58 %; the unchanged trace
  as the control), the evacuation's copy -21..-25 % instructions; whole
  sweeping collections -6..-14 % (hog -12 %), hog's total GC -11..-17 %
  (6 interleaved runs per build, loaded machine: +-10 % noise).
- **Where it stands now** (section 8): per collection at equal live the
  proved sweep is at or below a C++ mark-sweep (hog about 1.9x); the
  longest pause of the evacuate policy is 0.6-1.0x the C++ longest (a
  compaction) on large 32 / 128, mixed and hog, 1.5x on large 8; the sweep
  policy's 0.9-1.3x (its trigger's compaction), 2.1x on large 8. Total GC: at or below the C++ on mixed and
  hog, 1.4x on large 128, 2.8-5.8x on the small and medium large heaps,
  where the C++ scavenges and the proved collector always collects the
  whole heap.
- **Implemented and proved: `page-bounds`** (fix 2, host-only feature,
  section 11; branch `gc/outside-words`): the collection computes the
  bounds of its pages and the kind of search once from its checked page
  table and passes them to every lookup of the marker and of both
  updates as an explicit argument. Instructions per collection: hog's
  sweeping collection **-57..-61 %** (trace 338.5 -> 122.6 Minstr, the
  C++ mark is 113), its compaction -44 %; mixed -10..-12 % (sweep and
  evacuation); several interleaved heaps **-21..-25 %** against the
  previous head and within 2 % of the guess-and-binary-search lookup
  before `page-bracket` (the regression of LOOKUP.md 5 is gone); contiguous
  heaps +0.7..+1.0 % (trace +1.6 %); the evacuate policy's sweeps of the
  large heaps (pages with holes) +5..+8 % (not among the criteria; open).
  The proved sweep is now
  0.83-0.86x a C++ mark-sweep of the same heap in instructions on every
  workload, hog included (was 2.1x). Device library identical.

## 1. Method [measured]

- Builds: measurement copies of ab71d1e0d (`build/msrc-base`) and of the
  change (2a72111c3, `build/msrc-scan`), made by `scripts/mk-msrc.sh`
  (E5's per-phase ticks, `measure-glue.pl`, `measure-ticks.pl`) plus
  `scripts/hwc-glue.pl`: a perf_event group per thread, user mode only
  (`perf_event_paranoid` is 2: allowed for the own process; `perf` itself is
  not installed and no sudo): cycles, instructions, branch misses, L1D read
  misses, and either dTLB read misses or L2 misses (`HWC_EV5=l2`; Zen 3 has
  six counters, the NMI watchdog takes one). Read at every phase tick of
  the proved collections, around the C++ old-space collection's phases
  (mark; dest = finalizer marking + `compute_compaction_destinations`;
  finish = sweep or compaction) and around every collection (`GC1` lines:
  scavenges included). `GcStats::instructions` reads the same group.
  Counters ran 100 % of the time (no multiplexing) in every line.
- Workloads `trusted-load.toit` large 8/32/128, mixed 32/128, hog 3
  (gc-page-lookup/progs). Modes: `gen` (the C++ generational collector as
  it decides), `gens` (every old-space collection a mark-sweep,
  `TOIT_GC_FORCE=s`), `genc` (every one a compaction), `sweep`, `evac`,
  `rust` (the proved collector's three policies). 4 runs per mode (2 with
  dTLB, 2 with L2), two streams pinned to CPUs 6 and 10
  (`scripts/matrix.sh`). Per kind and phase: median over the collections at
  >= 90 % of the run's largest live size **of that kind** (as before), so
  the live size is printed with every number (`scripts/hwcsum.awk`).
- **Load**: the machine was busy throughout: load average 26-47 on 32
  hardware threads (another session's PCB jobs, then the model-checker run
  from about 19:35). Cycles are counted only while the thread runs, but an
  SMT sibling and the shared L3 inflate them: **cycle numbers carry +-20 %
  noise, up to +-70 % in the variant pairs' worst cases** (the trace, whose
  instructions do not change, serves as the control). Instructions and
  miss counts are stable. Thread-CPU ms and cycles agree on every ratio
  below to within that noise.
- callgrind with cache and branch simulation of the collections only
  (`scripts/cg.sh`, `--toggle-collect`), sweep mode and forced C++
  mark-sweep, large 32 and mixed 32 (`callgrind/*.out`).
- Logs: `logs/m-msrc-base-A`, `-B` (the matrix), `logs/base-AB.hwc` (its
  summary), `logs/m-msrc-{base,scan}-S{A,B}` (the variant pairs).

## 2. The yardstick: what the C++ collector does over a run [measured]

`gen`, per run (medians of 4 runs; `scripts/cppbehav.awk`, `hwcsum.awk` G
lines; Minstr / thread-CPU ms; Mcyc = million cycles):

| workload | scavenges | mark-sweeps: n, live, median / largest | compactions: n, live, cost | GC per run: ms / Mcyc (scavenges' share) | longest |
|---|---:|---|---|---|---|
| large 8 | 4014 | 4, <= 6.6 MB, 15.9 / 36.2 Minstr | 0 | 81 / 186 (77 %) | 6.8 ms / 20.5 Mcyc (a mark-sweep) |
| large 32 | 6535 | 5, <= 15.9 MB, 20.3 / 86.5 | 1, 26.4 MB, 324 Minstr | 256 / 654 (73 %) | 37.6 / 115 (the compaction) |
| large 128 | 14139 | 6, <= 63.7 MB, 60.0 / 346.4 | 1, 105.5 MB, 1289 | 1039 / 2903 (74 %) | 146 / 469 (the compaction) |
| mixed 32 | 7085 | 5, <= 15.8 MB, 18.0 / 76.2 | 3, up to 19.3 MB, 222 | 467 / 1284 (66 %) | 41.6 / 135 |
| mixed 128 | 11892 | 4, <= 15.8 MB, 24.1 / 72.6 | 3, 33-77 MB, 693 / 882 | 1178 / 3302 (67 %) | 139 / 430 |
| hog 3 | 29768 | 8, 15.6 / 129.5 | 3, 127 MB, 324 / 360 | 2521 / 6948 (87 %) | 87 / 270 |

- By count the C++'s typical OLD-SPACE collection is a mark-sweep (4-8
  per run against 0-3 compactions), but every one of them happens while
  the heap doubles towards its final size; **once the live size is
  reached, it compacts** (`compute_compaction_destinations` finds a page to
  regain), and that compaction is its longest pause on every workload but
  large 8. By count and by time its typical collection is a **scavenge**.
- Earlier documents: PAUSE.md's yardstick (the C++ longest pause is its
  compaction) is right. LOOKUP.md 9's and EVACUATE.md 9.5.1's "C++
  mark-sweep" columns are growth-phase mark-sweeps at a fraction of the
  live size in the same row. quiet-timings.md's "C++ gen" GC thread CPU is
  old-space only (its Minstr column includes the scavenges).

## 3. Per collection at the same live size [measured]

Medians, Mcycles / Minstr (`logs/base-AB.hwc`):

| workload (live) | C++ mark-sweep (`gens`) | C++ compaction | proved sweep | proved evacuation | proved compaction | sweep / C++ mark-sweep (cycles, instr) |
|---|---|---|---|---|---|---|
| large 8 (6.6 MB) | 20.0 / 36.2 | 41.1 / 80.4 (`genc`) | 16.2 / 31.1 | 26.0 / 57.8 | 32.3 / 96.5 | 0.81, 0.86 |
| large 32 (26.4) | 56.0 / 147.0 | 114.8 / 324.1 | 67.3 / 125.3 | 80.7 / 191.9 | 130.0 / 385.9 | 1.20, 0.85 |
| large 128 (105.6) | 309.5 / 580.5 | 468.4 / 1289.2 | 270.8 / 511.2 | 426.1 / 798.8 | 600.8 / 1544.6 | 0.88, 0.88 |
| mixed 32 (19.3) | 66.2 / 98.0 | 127.7 / 222.0 | 39.2 / 89.7 | 77.5 / 149.9 | 105.5 / 262.4 | 0.59, 0.92 |
| mixed 128 (77.2) | 262.2 / 386.4 | 382.8 / 882.2 | 157.9 / 358.8 | 312.2 / 589.6 | 405.9 / 1047.0 | 0.60, 0.93 |
| hog 3 (127-137) | 133.0 / 168.3 | 265.0 / 360.0 | 289.4 / 349.4 | (none) | 472.0 / 843.4 | 2.18, 2.08 |

The proved sweep is a C++ mark-sweep's equal on the large heaps and
cheaper on mixed; the evacuation costs 0.6-0.9x a C++ compaction in
cycles (0.6-0.7x in instructions); the proved compaction 0.8-1.3x in
cycles, 1.2x in instructions (PAUSE.md's placement gap). hog is the exception (sections 4, 5).

## 4. Per phase: cycles, IPC, misses [measured]

Full live size, medians; per 1000 instructions: branch mispredicts, L1D
read misses, L2 misses, dTLB read misses (`logs/base-AB.hwc`):

| phase | Mcyc | Minstr | IPC | brm | L1D | L2 | dTLB |
|---|---:|---:|---:|---:|---:|---:|---:|
| **large 128 (105.6 MB)** | | | | | | | |
| proved trace (sweep policy) | 185.4 | 326.1 | 1.76 | 0.008 | 6.84 | 6.38 | 0.097 |
| proved sweep phase | 75.1 | 185.0 | 2.46 | 0.52 | 11.0 | 0.30 | 0.170 |
| proved evacuation: copy / update | 24.5 / 108.4 | 60.9 / 231.5 | 2.48 / 2.14 | 1.22 / 0.02 | 11.7 / 10.1 | 0.55 / 0.50 | 0.21 / 0.18 |
| proved compaction: places / finish | 150.8 / 261.7 | 444.0 / 774.4 | 2.94 / 2.96 | 0.54 / 0.32 | 4.5 / 5.2 | 0.23 / 0.27 | 0.07 / 0.08 |
| C++ mark (`gens`) | 282.8 | 528.3 | 1.87 | 0.59 | 4.78 | 2.07 | 0.059 |
| C++ dest / sweep (`gens`) | 10.3 / 16.0 | 24.5 / 27.7 | 2.37 / 1.73 | 0.15 / 1.69 | 4.9 / 3.2 | 0.56 / 1.46 | 0.10 / 0.72 |
| C++ compaction's move-and-fix (`gen`) | 239.6 | 736.3 | 3.07 | 0.07 | 5.35 | 0.54 | 0.08 |
| **mixed 128 (77.2 MB)** | | | | | | | |
| proved trace | 120.0 | 275.4 | 2.29 | 0.008 | 5.29 | 0.50 | 0.075 |
| proved sweep phase | 37.6 | 83.8 | 2.23 | 0.09 | 15.8 | 0.42 | 0.25 |
| C++ mark (`gens`) | 233.0 | 336.0 | 1.44 | 0.38 | 5.21 | 2.56 | 0.079 |
| C++ dest / sweep | 10.9 / 18.3 | 24.1 / 26.3 | 2.21 / 1.43 | 0.15 / 2.06 | 4.8 / 4.1 | 0.34 / 2.11 | 0.11 / 0.93 |
| **hog 3 (127-137 MB)** | | | | | | | |
| proved trace | 214.1 | 338.5 | 1.58 | 0.28 | 5.21 | 5.71 | 0.11 |
| proved sweep phase | 72.1 | 10.8 | **0.15** | 0.51 | 28.5 | 23.8 | 3.39 |
| C++ mark | 104.0 | 113.1 | 1.09 | 1.71 | 9.74 | 9.65 | 0.31 |
| C++ dest / sweep | 11.3 / 17.0 | 24.3 / 30.9 | 2.16 / 1.82 | 0.15 / 0.95 | 4.8 / 2.5 | 0.58 / 0.93 | 0.13 / 0.38 |

Where the proved code loses, and where it does not (the task's list):

- **IPC in general**: it does not lose. Its trace runs at 1.6-2.3 against
  the C++ mark's 1.1-1.9 and needs 0.6-0.8x the instructions; branch
  mispredicts are negligible (0.01 per 1000 against 0.4-1.7: the proved
  marker's branches are regular, the C++'s `roots_do` with its virtual callback
  is not). Exception: on large 128 the proved trace takes 3x the L2 misses
  per instruction (2.1 M against 1.1 M per collection), unexplained here
  (the bitmap and tables are the same size as the C++'s; the order of
  traversal is depth-first in both).
- **The mark bitmap and line words in a separate table**: the C++ also
  keeps its mark bits in a side table (`GcMetadata::mark_bits_for`); the
  extra cost is not the bitmap but the **two table reads** per reference
  (`ftab`, `mtab`) plus the page guess (callgrind large 32: `pguess`,
  `pshift`, `space` 22 % of the trace's instructions), which the C++ does
  by arithmetic (`mark_bits_bias_`). Those tables stay in L1/L2 (34 KB
  each at 4228 pages): instructions, not misses.
- **Header / class-table decode**: once per object in the trace (as the
  C++), and **once more per object in the sweep**: the proved sweep has
  only start bits and must read every marked object's header to find its
  end (43 % of the sweep phase's instructions in callgrind, `obj_layout`);
  the C++ marks every word of a live object (`mark_all`) and sweeps 32
  words per mark word without reading the heap. This is the sweep phase's
  3x (large) and the hog sweep's IPC 0.15: one dependent DRAM miss per
  object (284 cycles per object, 23.8 L2 misses per 1000 instructions).
- **The mark stack, traversal order, bounds checks**: invisible (the
  stack index is masked; LIFO in both; no measurable cost in callgrind).
- **Prefetch**: the C++ does none (`grep prefetch`: nothing).
- **64-bit multiplications / divisions**: none left on the hot paths
  (`page-shift` removed the division; the offsets divide by the constant
  `W`, a shift).
- **hog's trace**: 338 against 113 Minstr. The List backing arrays are
  full of `null`, an object outside the process heap: 91 % of hog's
  lookups are of words outside every from-space page (LOOKUP.md 1), each a
  missed guess and an out-of-line `find_bracket` call where the C++ tests
  `in_new_or_old_space` inline. callgrind of a hog sweep run
  (`callgrind/sweep-hog.out`, self cost by source file): `find_bracket`
  33 % of the collections' instructions, the inline lookup (`space.rs`,
  `pguess.rs`, `pshift.rs` inside `empty_stack`) another 39 %: the page
  lookup is about 72 % of hog's collection work, the marker proper 17 %.

## 5. The mixed workload [measured]

There is no 5-6x. The C++ mark-sweep of the earlier tables (72.6 Minstr)
was a growth-phase collection at 15.8 MB live; the proved sweep at 77.3
MB. Forced to mark-sweep at 77.2 MB the C++ costs 386 Minstr / 262 Mcyc
(mark 336 / 233), against the proved sweep's 359 / 158: **0.93x in
instructions, 0.60x in cycles**. Per MB live the two collectors are
within 10 % in instructions on mixed and on large (C++ mark-sweep 5.0-5.5
Minstr/MB, proved sweep 4.6-4.8).

Does anything touch every word of pointer-free objects? No: callgrind
by source line (`callgrind/sweep-mixed32.out`, `sweep-large32.out`)
shows the trace's per-object work in `scan_obj` (slot loop over the
pointer range `lo .. hi` that `obj_layout` returns: empty for byte arrays
and strings), the sweep's per-object `obj_layout` and `next_marked`, and
`fill_run` writing one word per DEAD word (the C++ writes the same
one-word fillers, `fill_unmarked_words`). No interior mark bits are set,
nothing is filled inside live objects. The workload where per-word work
would show is hog (1 KB byte arrays): its trace instructions are the
`null` lookups, its sweep instructions only 10.8 M.

## 6. The fixes, ranked

Gains from the counters above at large 128 / mixed 128 / hog unless
stated; proof cost [estimate].

**(a) Statement-preserving changes in the crate**

1. **Done: `mark-scan`** (section 7). Gains as measured: sweep phase
   -18..-21 % cycles on large and mixed, -46 % on hog; evacuation copy
   -21..-25 % instructions; sweeping collections -6..-14 %.
2. **Done: `page-bounds`** (section 11; branch `gc/outside-words`). As
   measured: hog trace 338.5 -> 122.6 Minstr (the estimate below: 110-150),
   cycles -29 %; mixed trace -14 %; large +1.6 % (estimate: within 1-2 %);
   the multi-process regression of `page-bracket` gone. The original
   proposal:
   **Outside-the-heap words decided inline in the marker, with
   per-collection bounds as an explicit argument** (`lo = fs(0)`, `hi =
   fs(nf - 1) + pb`, computed once by the collection and passed through
   `mark_val`'s callers: `scan_obj`, `empty_stack`, `mark_root`, `rescan`,
   the finalizer and weak passes; NOT a `Ctx` field). A word outside `[lo,
   hi)` is no from-space object without any table read or call. Gain: hog
   trace 338 -> about 110-150 Minstr (to near the C++'s 113; the lookup is
   72 % of hog's collection instructions), cycles about -40..-50 %;
   mixed trace -5..-10 % (17-28 % of its lookups are outside); large
   within 1-2 % (6-7 % outside). With the same argument a contiguity flag would let the guess's miss path decide without the
   out-of-line search on single heaps, and a last-page cache (LOOKUP.md 2b,
   99.8 % hits) becomes possible. Proof: a new `Lk` value and its
   `lk_ok(c, lk)` precondition through about ten signatures; each
   decision checked against `fpages_ok` as `pbracket` does. 2-4 agent-days.
   Device: the bounds check is two compares; worth measuring there too.
3. **A sweep without the header decode**: mark every word of a live object
   (as the C++ does) or a second, end-of-object bit, so that the sweep
   works per mark word (popcount for the live words). Gain: the sweep phase
   -60..-70 % (large/mixed: 75 -> about 25 Mcyc, the C++'s level), hog's
   sweep about -80 %; the trace pays a range-of-bits write per object (a few
   %). Cost: high. `bits_ok` (start bits) is the invariant of every walker
   (places, update, slide, fused slide, evacuation copy and update,
   rescan); a second bit array has no memory (the glue's bitmap is one bit
   per word); "all words marked" changes `bits_ok` for every consumer.
   Weeks, and it touches the statement of the trace (`itrace::traced`, not
   trusted text).
4. **Prefetch in the marker** (prefetch an object's header when its
   reference is pushed, or a small FIFO before the stack): the trace is
   latency-bound on large (IPC 1.6-1.8, 6-7 L1D misses per 1000
   instructions). Usual gain in tracing collectors 10-30 % of marking
   [estimate]. Under Verus `core::arch::x86_64::_mm_prefetch` is an unsafe
   intrinsic without a vstd specification: it needs a wrapper with
   `external_body` (or an `assume_specification`) and the trivially sound
   spec "no effect": **a trusted addition** (a TRUSTED.toml entry), so it
   is the owner's decision, not done here. A safe alternative without trust
   (a plain read of the header word at push time, `rd` with the existing
   permissions) is a demand load, not a prefetch: it stalls the same way.
5. **The decoupled walk elsewhere**: `places`, `update`, `slide`,
   `fslide`, the evacuation's copy and update look for the next object from
   the end of the current one, like the sweep did. The same restructuring
   (search from `k + 1`) removes the dependent header chain there; gain
   mostly on heaps of large objects (hog's places run at IPC 0.76).
   Statement-preserving, a day per walker.
6. Not worth it: traversal order, the mark stack, bounds checks, the
   multiplications (section 4).

**(b) Data layout the C++ glue supplies (would change trusted clauses;
described only)**

- A direct address -> page-index table (or the C++'s arithmetic
  `mark_bits_bias_` scheme: metadata at a fixed offset from the address)
  given by the glue: removes `find_page` and both table reads per
  reference (22 % of the trace's instructions on large 32; all of hog's
  outside-the-heap cost). Needs a derivation clause (`entry::derive`) for
  the table's storage and meaning: a trusted addition.
- Mark bits for every word (as 3 above) need no new memory (the bitmap
  already has a bit per word); the change is the crate's invariant, not a
  trusted clause, unless the glue reads the bits after a collection
  (it clears them: check before changing).
- Mark bits inline in headers: no; the side bitmap is what makes the
  sweep (and the C++'s) cheap.

**(c) Policy**

- **The generational minor collection** (GENERATIONAL.md, the proved
  `gmin` over the swept pages): the C++ spends 66-87 % of its GC cycles in
  4000-30000 cheap scavenges; every proved collection is a full one. This
  is the whole total-GC gap of large 8 (5.8x) and large 32 (2.8x) and most
  of large 128's (1.41x).
- **Evacuate rather than compact**: the evacuate policy's longest pause is
  0.6-1.0x the C++ longest on large 32 / 128, mixed and hog (1.5x on large
  8); the sweep policy's trigger compaction 0.9-1.3x (2.1x on large 8).

## 7. Implemented: `mark-scan` [proved, measured]

### 7.1 The change

Host-only crate feature `mark-scan` (`verified/gc/Cargo.toml`; set by the
staticlib's `sandbox-gc-host` and by `check.sh`'s host configurations):

- `src/mscan.rs` (new): `next_marked_tz`, `mark::next_marked`'s contract,
  by whole mark words: the next set bit at or after bit `b` of mark word
  `x` is `b + (x >> b).trailing_zeros()` (one `tzcnt`); `lemma_shr_bit`,
  `lemma_next_bit` (bit_vector and vstd's `axiom_u32_trailing_zeros`).
  `mark::next_marked` calls it under the feature (its contract and its
  statements otherwise unchanged). Every walker of the mark bits uses
  `next_marked`: the sweep, places, update, slide, fused slide, the
  evacuation's copy and update, rescan.
- `src/swscan.rs` (new): `sweep_page_d`, `sweep::sweep_page`'s contract:
  the next marked object is searched from the word after the current
  object's START (`next_marked(k + 1)`), not from its end, so it does not
  wait for the current object's header; `lemma_next_after` (no mark bit
  inside a marked object, from `swlive::lemma_inside_nostart`) gives that
  the next start is at or after the current end. `sweep::sweep_page` calls
  it under the feature.

Trust: no `assume`, `admit`, `external_body`, no TRUSTED.toml change (the
audit unchanged). `u32::trailing_zeros` is specified by vstd
(`std_specs::bits`, `assume_specification` with `u32_trailing_zeros` and
the proved `axiom_u32_trailing_zeros`): vstd's trusted base, which the
core crate already relies on for `leading_zeros` (`prims/ints.rs`,
`prims/fp.rs`); the gc crate did not use it before. Say so to the owner.

### 7.2 Checks

- `verified/gc/check.sh`, all sections (`logs/gc-check.log`): **887
  verified, 0 errors in gc and gc32; 881 in gc-host and gc32-host** (873
  in each before: +14 plain, +8 host; under `mark-scan` the old loops of
  `next_marked` and `sweep_page` after the feature's `return` are dead
  code, whose 6 obligations Verus no longer counts; the new functions are
  verified in every configuration); audit unchanged; tests 39 per width;
  nopanic (device features: unchanged code).
- `verified/check.sh --only verus,verus32,verus-cargo,verus-gc,rlimit-margin,audit`:
  passed (`logs/check-gate.log`); no function above 50 % of its limit, no
  rlimit raised.
- Seed and crate-name stress (`gc-generational/bench_crate.sh`, widths 64
  and 32, crate names lib / toit_gc / zzz, seeds 0-3: 24 runs,
  `logs/bench.log`): 0 failures anywhere; share of the 30 M limit:
  `sweep_page_d` 3.3-5.2 %, `next_marked_tz` 1.0-1.5 %, the lemmas 0.1-0.2 %.
- Device staticlib byte-identical: `gc-generational/cmpcode.sh` against
  19d816fff, xtensa-esp32 and thumbv7m "identical after normalization"
  (`logs/cmpcode.log`). `mark-scan` is not enabled on devices.
- Host sandbox ctests (`build/host-rgc`: `TOIT_SANDBOX_RUST_GC`, `_SWEEP`,
  `_EVACUATE`, release, the staticlib's host features incl. `mark-scan`),
  `TOIT_SANDBOX_GC_VERIFY=1`, `SWEEP_MIN_KB=0`: **199/199** in each of
  `rust-inplace-all`, `rust-sweep-all`, `rust-evacuate-all`
  (`logs/ctest-*.log`).

### 7.3 Before / after [measured]

Builds interleaved per run (`BUILDS="msrc-base msrc-scan"`), two series:
S (4 runs per mode, all six workloads, load 38-47, `logs/compare-S.txt`)
and T (6 runs per mode, sweep and evacuate policies, large 32 / 128,
mixed 128, hog; load 23-34; `logs/compare-T.txt`). Series T, medians at
full live size; the trace's code is unchanged and serves as the control:

| workload: phase or collection | Minstr base -> scan | Mcyc base -> scan | control: trace Mcyc |
|---|---|---|---|
| large 32: sweep phase | 43.7 -> 41.9 (-4 %) | 22.8 -> 18.3 (-20 %) | 61.8 -> 60.1 |
| large 32: sweeping collection | 125.3 -> 123.5 | 84.6 -> 79.4 (-6 %) | |
| large 32: evacuation's copy | 9.5 -> 7.1 (-25 %) | 4.0 -> 3.3 (-17 %) | |
| large 128: sweep phase | 185.0 -> 170.6 (-8 %) | 86.3 -> 68.4 (-21 %) | 228.8 -> 207.8 (-9 %) |
| large 128: sweeping collection | 511.2 -> 496.8 (-3 %) | 323.4 -> 277.4 (-14 %) | |
| large 128: evacuation's copy / its sweep phase | 60.9 -> 45.5 (-25 %) / 180.1 -> 169.9 | 24.1 -> 23.4 / 82.8 -> 78.0 | 228.1 -> 246.4 (+8 %) |
| mixed 128: sweep phase | 83.8 -> 86.8 (+4 %) | 43.4 -> 35.5 (-18 %) | 132.8 -> 119.9 (-10 %) |
| mixed 128: sweeping collection | 359.1 -> 361.8 | 175.4 -> 155.5 (-11 %) | |
| mixed 128: evacuation's copy / its sweep phase | 34.5 -> 27.1 (-21 %) / 92.5 -> 88.4 | 18.5 -> 16.3 / 49.0 -> 37.2 (-24 %) | 157.8 -> 147.1 (-7 %) |
| hog: sweep phase | 10.8 -> 17.1 (+58 %) | **95.7 -> 52.1 (-46 %)** | 235.1 -> 238.5 (+1.5 %) |
| hog: sweeping collection | 285.7 -> 291.9 | 327.8 -> 289.2 (-12 %) | |

Per run (series T): hog total GC -11 % (sweep policy) / -17 % (evacuate
policy), its longest pause -14 % / -9 %; large 128 sweep policy total
-10 %; the others within the noise (+-10 % between interleaved runs of the
same build). Series S agrees in sign on the sweep phase everywhere but its
cycles are noisier (identical-code traces differ by up to 70 %).

Reading: the sweep phase is -18..-21 % in cycles on large and mixed and
-46 % on hog, with few or MORE instructions: the gain is overlapped header
misses (the decoupled walk), not instructions; the trailing-zeros walk
cuts the evacuation's copy by a quarter in instructions. The evacuation's
update gained +5 % instructions on large (its walk now calls the
trailing-zeros version, code layout), within the cycle noise. Whole
sweeping collections: -6..-14 % (large, mixed), -12 % (hog).

## 8. Where the proved collector stands (corrected)

Against the C++ collector's actual behaviour (section 2), all modes of
one session (`logs/base-AB.hwc`, before `mark-scan`; Mcycles, thread-CPU
ms in parentheses where it matters). `mark-scan` (7.3) lowers the
sweeping collection by a further 6-14 % (hog 12 %) and hog's totals by
11-17 %.

| workload | typical C++ collection | proved sweep at full live / C++ mark-sweep at the same live | longest: C++ / sweep policy / evacuate policy | GC per run: C++ / sweep policy / evacuate policy |
|---|---|---|---|---|
| large 8 | scavenge 0.04 Mcyc | 16.2 / 20.0 (0.81x) | 20.5 / 43.9 (2.1x) / 30.6 (1.5x) | 186 / 1082 (5.8x) / 1371 (7.4x) |
| large 32 | scavenge 0.07 | 67.3 / 56.0 (1.20x) | 115 / 154 (1.34x) / 91 (0.79x) | 654 / 1844 (2.8x) / 1781 (2.7x) |
| large 128 | scavenge 0.15 | 270.8 / 309.5 (0.88x) | 469 / 589 (1.26x) / 452 (0.96x) | 2903 / 4099 (1.41x) / 4906 (1.69x) |
| mixed 32 | scavenge 0.12 | 39.2 / 66.2 (0.59x) | 135 / 121 (0.90x) / 83 (0.62x) | 1284 / 1277 (0.99x) / 1567 (1.22x) |
| mixed 128 | scavenge 0.19 | 157.9 / 262.2 (0.60x) | 430 / 500 (1.16x) / 346 (0.81x) | 3302 / 2885 (0.87x) / 3651 (1.11x) |
| hog 3 | scavenge 0.20 | 289.4 / 133.0 (2.18x) | 270 / 295 (1.09x) / 232 (0.86x) | 6948 / 4110 (0.59x) / 3130 (0.45x) |

In thread CPU (same runs): longest C++ 6.8 / 37.6 / 146 / 41.6 / 139 /
86.7 ms, sweep policy 14.6 / 46.7 / 186 / 39.7 / 141 / 89.9, evacuate
policy 10.6 / 29.7 / 152 / 31.3 / 118 / 74.3; GC per run C++ 81 / 256 /
1039 / 467 / 1178 / 2521 ms, sweep policy 353 / 557 / 1358 / 436 / 844 /
1341, evacuate policy 443 / 566 / 1640 / 562 / 1145 / 1014.

So: **per collection** the proved sweep is the C++ mark-sweep's equal or
better at the same heap, except hog (the outside-the-heap lookups and the
header chain: item 2 and `mark-scan`). **Longest pause**: with the
evacuate policy at or below the C++'s on every heap from 19 MB up, 1.5x on
the 6.6 MB heap. **Total GC**: at or below the C++'s on mixed and hog,
1.4-1.7x on large 128, 2.7-7.4x on large 8 / 32. The remaining large gap
is structural (no minor collection: every proved collection traces the
whole heap), not the proved code's speed.

## 9. What earlier documents overstated (or understated)

- **SWEEP.md 9.7** ("a sweeping collection costs 0.40-0.52x a C++
  old-space collection in instructions on the large heaps"; "the typical
  full collection is a sweep at 0.4-0.5x the C++ old-space collection's
  work"): the C++ old-space collection at those live sizes is a
  COMPACTION. Against a C++ mark-sweep of the same heap the sweep is
  0.85-0.93x in instructions (0.6-1.2x in cycles): about even, not half.
- **LOOKUP.md 9 / quiet-timings.md** (the "C++ mark-sweep" column, and
  "proved GC totals 1.4-13x the C++ generational collector's thread
  CPU"): the mark-sweep column is the largest growth-phase mark-sweep (at
  15.8-63.7 MB where the row's proved collections have 19.3-105.6 MB); the
  C++ GC thread CPU counted its old-space collections only, not its
  scavenges. With scavenges the proved sweep policy's total GC is 0.6-5.8x
  the C++'s.
- **EVACUATE.md 9.5.1** (the same "C++ mark-sweep" column).
- **The brief of this study** ("the proved sweep is 1.4-1.5x the C++
  mark-sweep in instructions and 1.9-2.3x in time on the large workloads,
  5-6x on mixed 128"; "6.5 against 9.6-10.8 Minstr/ms"): built on that
  column; at equal live size 0.85-0.93x / 0.6-1.2x, and the proved code's
  IPC is the C++'s or better.
- Unchanged and right: PAUSE.md's and EVACUATE.md's longest-pause
  yardstick (the C++ longest IS its compaction, except at large 8), and
  EVACUATE.md 9.5.2's total GC in instructions (scavenges included).

## 10. What remains

- Item 2 of section 6: done (section 11). Left of it: the evacuate
  policy's sweeps of the large heaps (pages with holes) pay +5..+8 %
  instructions (11.5); the remaining lookup callers (section 11.2).
- The sweep's header decode (item 3): the sweep phase's remaining 3x.
- The decoupled walk in places / update / slide / evacuation (item 5).
- The trace's 3x L2 misses per instruction on large 128 (section 4):
  unexplained.
- A quiet machine for the cycle effect of `mark-scan` on large and mixed.
- Devices: `mark-scan` is off there; on the ESP32 (no `tzcnt`: Xtensa has
  `nsau`, count leading zeros; RISC-V without Zbb has no count
  instruction) `trailing_zeros` may be a loop or a table: measure code size
  and cycles before enabling.
- Fix 5 (the decoupled walk in places / update / slide / evacuation): not
  attempted on this branch. The counters rank `places` on hog first (102
  Mcyc at IPC 0.62, 4.9 L2 misses per 1000 instructions: latency-bound);
  the fused slide and the evacuation's update run at IPC 2.1-3.0 on large
  and mixed (not latency-bound: little to gain). `places` sets every
  word's bit of an object while it walks (`fill_bits`), so the search from
  `k + 1` must happen before the current object's bits are filled: more
  than the day the item estimated.
- `page-bounds` on devices: the bounds are two compares per lookup;
  measure there (LOOKUP.md 6) before enabling.

## 11. Implemented: `page-bounds` (fix 2) [proved, measured]

Branch `gc/outside-words` from `gc/time-study` 22fd918b8 (a side branch,
hosts only). Copy, scripts and logs:
`opentoit-sandbox-artifacts/gc-time-study/outside-words/` (`scripts/`,
`logs/`, `callgrind/`).

### 11.1 The change

Host-only crate feature `page-bounds` (`verified/gc/Cargo.toml`; set by
the staticlib's `sandbox-gc-host` and by `check.sh`'s host
configurations):

- `src/plk.rs` (new): `Lk`, what a collection knows of its page table:
  the bounds `lo = fs(0)` and `hi = fs(nf - 1) + pb`, the page size's
  log2 `sh` and the kind of search; `lk_ok(c, lk)` ties them to the table
  (for the contiguous kind also `contig(c)`: page `i` starts at `fs(0) + i
  * pb`). `lk_ok` is opaque outside `plk` (revealed in `make_lk`,
  `find_page_lk`, `lemma_quotient`): with its body visible, the
  contiguity quantifier made `mark_val` and `empty_stack` fail under some
  Z3 seeds (the stress of 11.3). `make_lk` computes it once per collection from the table
  `check_ftab` checked: two table reads, the contiguity test (the last
  page `nf - 1` pages after the first; `lemma_contig` from
  `pbracket::lemma_spread`) and, for tables with holes, a count of the
  pages the guess from page 0 finds (`guessed`, a loop over the table that
  only chooses the search). `find_page_lk` has `space::find_page`'s
  contract: a word at or below `lo` or at or above `hi` is in no page (two
  compares, `lemma_outside`); contiguous pages: the quotient by a shift,
  no table read (`lemma_quotient`); holes, with the guess finding at least
  half the pages: the guess from `lo` checked against the table, the
  bracketed search (`pbracket::find_bracket`) on a miss; otherwise
  (interleaved heaps): the binary search, inline (`find_bin`).
- The argument: `lk: Lk` passed by value through the marker (`mark_val`,
  `scan_obj`, `empty_stack`, `rescan`, `drain_all`, `mark`; in `itrace`
  `restore_ip`, `weak_ip`, `mark_root`, `fin_node_ip`, `fin_ip`,
  `trace_ip`), the compaction's update (`new_word`, `update_obj`,
  `update_heap`, `update_roots`, `fused_word`, `fslide_obj`, `fslide`,
  `inplace::finish`) and the evacuation's update (`ev_word`,
  `ev_update_obj`, `ev_update_kept`, `ev_update_target`, `ev_update_heap`,
  `ev_update_roots`), with `lk_ok(*c, lk)` added to their `requires` and
  loop invariants. The collections compute it after `check_ftab`
  (`icollect::collect_ip`, `sweepst`, `evst`, `inplace::collect_inplace`).
  It is not a `Ctx` field and nothing comes from the glue: `entry::derive`,
  TRUSTED.md and TRUSTED.toml are unchanged. Every `ensures` is unchanged;
  each lookup `let pi = find_page(..)` became two statements under
  `cfg(not(feature))` / `cfg(feature)`, so the device statement is the
  same text. `update::new_word` is `inline(always)` on hosts (`cfg_attr`;
  otherwise its call per slot appeared in the fused slide).
- Devices: without the feature `Lk` has no fields (a zero-sized value,
  passed as nothing), `lk_ok` is `true`, `make_lk` returns `Lk {}`; the
  device staticlib is byte-identical (11.3).
- The crate's tests (`tests/collect.rs`) and `nopanic` harness pass
  `make_lk(..)` to `mark`, `update_heap`, `update_roots`.

Trust: no `assume`, `admit`, `external_body`, no TRUSTED.toml change, no
rlimit raised.

### 11.2 Where the lookups meet words outside

callgrind by caller (`scripts/cg.sh`, `scripts/cgcmp.sh`,
`callgrind/*-l8.out`, `*-m2l8.out`): the out-of-line search was called
from `empty_stack` (the marker's slots, `mark_val` inlined there: 6.6 M per
large 8 evacuate-policy run), `ev_update_heap` (`ev_word` inlined: 0.69 M),
the roots' `mark_val` (3.7 k) and `ev_word` (0.9 k); the fused slide's
`new_word` hits the guess on its contiguous tables but meets the same
outside words as the trace (hog's compaction: -44 % instructions with
the update converted). All of these take `lk`. Not
converted (never outside, or rare): the slide's destination lookups
(`slide`, `fslide`: one per live object, always inside), `itrace::locate`
and `fin::key_status` (weak and finalizer nodes), `gscan` (the
generational scan, not in these modes), `collect.rs` (the Cheney copy).

### 11.3 Checks

- `verified/gc/check.sh`, all sections (`logs/gc-check.log`): **892
  verified, 0 errors in gc and gc32; 899 in gc-host and gc32-host** (887 /
  881 before); audit unchanged (3 entries); tests 39 per width; nopanic
  (device code sizes unchanged).
- `verified/check.sh --only verus,verus32,verus-cargo,verus-gc,rlimit-margin,audit`:
  passed (`logs/check-gate.log`); no function above 50 % of its limit.
- Seed and crate-name stress (`scripts/bench_crate.sh`, a copy of
  `gc-generational/bench_crate.sh` with `HOST=1` for the host features;
  `logs/bench.log`, `logs/bench-host.log`; widths 64 and 32, crate names
  lib / toit_gc / zzz, seeds 0-3: 24 runs each, with and without the host
  features): the first host run found `mark_val` (64 bits, seed 3) and
  `empty_stack` (32 bits, seeds 1 and 3) failing, the second (after
  `lk_ok` became opaque) `mark_val` (seeds 0 and 2): its `assert(bits_ok(..))`
  after setting a bit; stating the conjunct `mshape` first (3b6a2118e)
  fixed it. Final: **0 failures in 48 runs**; the largest share of the 30 M
  limit anywhere 41.1 % (`places::lemma_inner_step`, untouched); the
  touched functions: `mark_val` 8.3-10.6 %, `restore_ip` 14.4-31.9 % (33.0
  % before), `fslide` 13.0-25.5 % (23.7 %), `plk` functions at most 0.7 %.
- Device staticlib: `gc-generational/cmpcode.sh` against 19d816fff,
  xtensa-esp32 and thumbv7m "identical after normalization" for the
  marker step, the updates step and the final code (`logs/cmpcode.log`).
- Host sandbox ctests (`build/host-rgc`, the staticlib's host features
  incl. `page-bounds`), `TOIT_SANDBOX_GC_VERIFY=1`, `SWEEP_MIN_KB=0`:
  **199/199** in each of `rust-inplace-all`, `rust-sweep-all`,
  `rust-evacuate-all` (`logs/ctest-*.log`).

### 11.4 The variants measured

All verified. base = 22fd918b8 (the guess and `page-bracket`); nobr = the
same without `page-bracket` (the guess and the binary search inline: the
multi-process reference of LOOKUP.md 5). Instructions, trace per
collection at full live size; interleaved heaps: GC per run against nobr
(`logs/compare-b*.txt`, `compare-final*.txt`):

| variant | contiguous (sweep mode) | holes (evacuate policy's sweeps, large) | mixed | hog | interleaved heaps vs nobr | compaction's finish |
|---|---|---|---|---|---|---|
| b1 052cb6412: marker only, bounds first, kind by address span | -1.0 % | +15..+25 % | -11 % | -64 % | +10..+14 % (large) | 0 |
| b2 164bfee41: + updates, kind by guessed pages, binary search out of line | -1.0 % | +15..+23 % | -5..-11 % | -60 % | +8..+14 % (large) | +10..+20 % |
| b3 57b0377d0: guess first for holes, binary search inline | +6 % | +12..+14 % | -11 % | -25 % (below-heap words missed the bound) | +2..+8 % (large) | +11..+20 % |
| **b4 483abeeba: bounds, then per kind; `new_word` inline** | **+1.6 %** | **+7..+11 %** | **-11..-14 %** | **-64 %** | **-0.7..+1.8 % (mixed -11 %)** | **+0.8 %** |
| b5 468734b2e: one guess from `lo` with the table check for both | +9 % | +6..+7 % | -6..-9 % | -64 % | -0.2..+1.1 % | +2 % |

b5 is reverted (a4948a543): the branch's code is b4. LOOKUP.md 4's
lesson, sharper: every per-lookup compare or load costs about 1.5 % of
the trace, and what the compiler inlines decides the rest (b2's
out-of-line binary search cost about 15 instructions per lookup in call
and spills; b3's larger inline code made the contiguous trace +6 %).

### 11.5 Before / after [measured]

Builds `msrc-base` (22fd918b8) and `msrc-b4` (483abeeba), interleaved per
run, 6 runs per mode (3 with L2, 3 with dTLB misses), two streams pinned
to CPUs 6 and 10, load 12.9-24.6 (`logs/m-msrc-{base,b4}-F1`, `-F2`,
`logs/compare-final.txt`). Medians at full live size; cycles carry the
noise of section 1 (phases whose code did not change moved by up to 35 %
between the builds here):

| workload: collection (its phase) | Minstr base -> b4 | Mcyc base -> b4 |
|---|---|---|
| large 8: sweep (trace) | 30.80 -> 31.12 (20.39 -> 20.71) | 13.4 -> 13.0 |
| large 32: sweep (trace) | 123.45 -> 124.73 (81.54 -> 82.82) | 55.7 -> 54.9 |
| large 128: sweep (trace) | 496.8 -> 502.0 (326.1 -> 331.3) | 275.2 -> 229.9 |
| large 128: evacuation (update) | 784.5 -> 783.8 (242.8 -> 237.0) | 414.2 -> 341.4 |
| large 32 / 128: the evacuate policy's sweep | 135.7 -> 143.0 / 674.1 -> 728.1 | 59.9 -> 63.9 / 320.6 -> 219.7 |
| large 128: compaction (finish) | 1531.5 -> 1543.0 (770.6 -> 777.0) | 647.9 -> 480.2 |
| mixed 32: sweep (trace) | 90.83 -> 81.21 (68.99 -> 59.37) | 37.8 -> 28.8 |
| mixed 128: sweep (trace) | 361.95 -> 323.60 (275.41 -> 236.98) | 148.2 -> 103.1 |
| mixed 128: evacuation (update) | 568.3 -> 513.8 (189.9 -> 165.4) | 199.1 -> 236.5 |
| mixed 128: compaction | 1043.6 -> 994.2 | 278.1 -> 332.0 |
| hog: sweep (trace) | **355.7 -> 139.8 (338.5 -> 122.6)** | **218.6 -> 166.8 (184.5 -> 130.4)** |
| hog: compaction (trace) | 843.7 -> 468.7 (333.4 -> 113.8) | 407.1 -> 332.0 |

Per run (G lines): hog's total GC -29 % in cycles (sweep policy, 3150 ->
2222 Mcyc) / -24 % (evacuate policy), its longest collection -25 % / -19 %;
the other workloads within the noise (-18..+13 %).

Several interleaved heaps (`progs/multi-load.toit`, the three builds
interleaved, 3 runs per mode, CPU 18, load 12.9-27.5, `logs/m-msrc-*-FM`,
`logs/compare-final-multi.txt`): GC instructions per run (all processes'
collections), nobr / base / b4:

| spec | sweep policy | evacuate policy |
|---|---|---|
| 2 x large 8 | 9406 / 12089 / 9529 (+1.3 % vs nobr) | 10149 / 12984 / 10240 (+0.9 %) |
| 4 x large 8 | 18728 / 24031 / 19063 (+1.8 %) | 20251 / 25992 / 20347 (+0.5 %) |
| 3 x large 32 | 20903 / 25706 / 21074 (+0.8 %) | 20555 / 25566 / 20417 (-0.7 %) |
| 4 x mixed 8 | 16175 / 19185 / 14320 (-11.5 %) | 18290 / 21710 / 16268 (-11.1 %) |

The trade-off of LOOKUP.md 10, against its three criteria: contiguous
heaps +0.7..+1.0 % per collection (the criterion was within 1 %: met at
its edge; the trace alone +1.6 %); interleaved heaps within 2 % of nobr
(met; -21..-25 % against the previous head); the single-heap gains of
mixed and hog kept and enlarged. Not met, and not among the criteria:
the evacuate policy's sweeps of the large heaps (+5..+8 % per sweeping
collection; their evacuations: large 32 / 128 even, large 8 +8 %): the
bounds compare
and the kind dispatch on a table with holes, where few words are outside.

### 11.6 Against the C++ collector's actual behaviour

The C++ modes on the base build (`logs/m-msrc-base-C1`, `logs/cpp-C1.hwc`,
4 runs per mode, load 25.6-42.4: another session than 11.5, so the cycle
ratios carry both sessions' noise; the instruction ratios are exact).
Each comparison names the C++ collection (section 2):

| workload | proved sweep (b4) / C++ mark-sweep at the same live (`gens`): Minstr; Mcyc | longest: C++ (gen) / sweep policy / evacuate policy, Mcyc | GC per run: C++ (gen, scavenges included) / sweep / evacuate policy, Mcyc |
|---|---|---|---|
| large 8 (6.6 MB) | 31.1 / 36.2 (0.86x); 13.0 / 19.3 | 23.8 (a growth mark-sweep) / 35.9 (1.5x) / 28.3 (1.2x) | 203 / 926 (4.6x) / 1025 (5.0x) |
| large 32 (26.4) | 124.7 / 147.0 (0.85x); 54.9 / 82.3 | 136.2 (the compaction) / 120.2 (0.88x) / 104.0 (0.76x) | 729 / 1493 (2.0x) / 1780 (2.4x) |
| large 128 (105.5) | 502.0 / 580.5 (0.86x); 229.9 / 284.4 | 460.7 (the compaction) / 601.3 (1.3x) / 395.7 (0.86x) | 2890 / 3791 (1.3x) / 3875 (1.3x) |
| mixed 32 (19.3) | 81.2 / 98.0 (0.83x); 28.8 / 80.3 | 151.8 (a compaction) / 77.0 (0.51x) / 68.9 (0.45x) | 1417 / 953 (0.67x) / 1151 (0.81x) |
| mixed 128 (77.2) | 323.6 / 386.4 (0.84x); 103.1 / 319.2 | 522.1 (a compaction) / 377.2 (0.72x) / 255.1 (0.49x) | 3416 / 1901 (0.56x) / 2291 (0.67x) |
| hog (127) | **139.8 / 168.3 (0.83x; was 2.1x)**; 166.8 / 173.4 | 301.4 (a compaction) / 192.3 (0.64x) / 195.1 (0.65x) | 6703 / 2222 (0.33x) / 2256 (0.34x) |

The typical C++ collection by count and by time remains the scavenge
(4000-30000 per run, 0.04-0.19 Mcyc each). With `page-bounds` the proved
sweep costs 0.83-0.86x a C++ mark-sweep of the same heap in instructions
on every workload; hog is no longer the exception. The total-GC gap on
large 8 / 32 is the missing minor collection (section 6c), not the
lookup.
