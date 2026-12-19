# The page lookup without the contiguity assumption (host feature `page-bracket`)

Branch `gc/page-lookup` from `gc/evacuate-e5` 8bf6643ec (a SIDE branch:
it carries the then proposed (in force since 2026-12-19) sweeping and evacuating glue; nothing
here reaches the main line without the owner). Hosts only; the device code
is unchanged (section 6). Copy, scripts and logs:
`opentoit-sandbox-artifacts/gc-page-lookup/` (`scripts/`, `logs/`).

Tags as in PAUSE.md: **[measured]** (script and log named), **[proved]**
(Verus, 64 and 32 bits), **[estimate]**.

## 0. Short version

- **The problem was two problems** [measured]. Every reference the marker,
  the update or the slide follows is a `space::find_page` call; with
  `page-guess` the O(1) guess answers when the pages are contiguous from
  the first, and a binary search (8-11 iterations) runs otherwise. It
  runs (a) for references into pages above a hole (evacuate mode: 12-25 %
  of the sweeps' lookups, 12-143 holes below the page on average), and
  (b) for every word that is in no from-space page at all, above the last
  page or below the first (the guess makes no claim, and the search
  searches the whole table to find nothing): 17-28 % of all lookups on
  the mixed workloads in BOTH modes, 91 % on hog, 2-7 % on large. (b) was
  not known. On several processes' interleaved heaps the guess hits
  0-1 %.
- **Chosen: a cold bracketed search behind the unchanged guess**
  [proved]: when the guess misses, `pbracket::find_bracket` (out of line)
  decides a word outside the heap by page 0 and the last page; when the
  holes are few (span at most 1.25x the pages) it probes the guess and the
  guess from above (a run of holes costs one probe), each narrowing the
  binary search's bracket by the page distance; then the binary search.
  No new input, no derive clause, `find_page`'s contract unchanged.
- **Result** [measured, instructions, section 5]: single heaps: mixed
  -13..-25 %, hog -55..-68 %, the proved compaction on mixed -11 %, hog
  -61 %; the evacuate-mode sweep at large 128 -6 %, large 32 -2 %, large
  8 +7 %; contiguous heaps within 1 %. Longest pause against the C++
  longest: mixed 32 0.79 -> 0.69, mixed 128 0.88 -> 0.69, hog 3.05 -> 1.01,
  large unchanged (large 8 still 1.62). The evacuate-mode penalty does
  not disappear (large 128: +42 % -> +32 %): half of it is not the lookup.
  **Several interleaved heaps: +23-35 % GC instructions** (the guess never
  hits, the end-page checks and the call do not shorten the search):
  a regression, not fixed here (section 7).
- **The lesson of the five variants measured first** (section 4): on the
  instruction metric a binary-search iteration on a cache-resident table
  costs about 10 instructions; an interpolating probe with its
  bookkeeping 20-30, and any change to the inline hit path costs on
  every lookup. Only cheap decisions (outside the heap) pay everywhere.

## 1. The measured problem

Counting copy (`scripts/lkstat.rs`, `count-patch.pl`: `find_page` wrapped,
every lookup classified and every candidate simulated on the real page
table and word; never committed), host build with the proved sweeping and
evacuating collections, `trusted-load.toit` as in EVACUATE.md 9.5, and
`progs/multi-load.toit` (P processes running `large`/`mixed` at once).
Logs `logs/c4-evac`, `c4-sweep`, `c4-multi`, table `logs/c4-table.txt`
(`scripts/lksum.awk`). Per collection kind, summed over a run:

| workload, collections | holes (max) / pages | guess hits | missed, in a page | outside the heap | holes below the page (mean) | search iterations per miss |
|---|---|---:|---:|---:|---:|---:|
| large 8, evac-mode sweeps | 31 / 273 | 76.5 % | 23.2 % | 0.3 % | 24 | 7.1 |
| large 32, evac-mode sweeps | 42 / 1088 | 86.0 % | 12.4 % | 1.6 % | 16 | 8.2 |
| large 128, evac-mode sweeps | 189 / 4228 | 67.2 % | 25.3 % | 7.5 % | 143 | 9.5 |
| large 128, evacuations | 0 / 5177 | 93.1 % | 0 | 6.9 % | - | 8.3 |
| large 128, sweep mode | 0 / 4655 | 94.0 % | 0 | 6.0 % (below) | - | (12) |
| mixed 32, evac-mode sweeps | 26 / 815 | 72.1 % | 10.4 % | 17.5 % | 12 | 8.6 |
| mixed 128, evac-mode sweeps | 60 / 3178 | 59.9 % | 18.7 % | 21.4 % | 37 | 10.0 |
| mixed 128, sweep mode | 0 / 3175 | 78.0 % | 0 | 22.0 % | - | 9.5 |
| hog 3, both modes | 4988 / 5666 | 7.4 % | 1.2 % | 91.4 % | 3474 | 10.6 |
| 2 processes, large 8 | 311-341 / 315-340 | 0-1 % | 95-99 % | 0.2-1 % | 119-144 | 6.8-7.2 |
| 4 processes, large 8 | 929-1012 / 315-338 | 0-0.2 % | 97-99 % | 0.3-1 % | 361-424 | 6.9-7.0 |
| 3 processes, large 32 | 2408-2541 / 1243-1272 | 0 % | 93-94 % | 2-5 % | 843-885 | 8.2-8.5 |

("Outside the heap" above the last page except where marked; a word
below the first page also paid a full search with the old code. Search
iterations: of the binary search the guess left.) The multi-process
layouts (`logs/c-runs`, `TOIT_LK_RUNS=1`) are runs of 1-30 pages with gaps
of 1-100 pages: no density a single interpolation captures.

The cost [measured]: at large 128 an evacuate-mode sweep does 7.0 M
lookups, 2.2 M of them a search of about 9 iterations (19.8 M iterations):
of the order of 140 M of the trace's 551 M instructions; the sweep mode's
sweep traces in 321 M. So the holes explain roughly half of the 12-47 %
penalty in instructions; the rest is not the lookup (the sweep mode's
sweeps do twice as many lookups, 14.0 M, and trace in fewer instructions:
not analysed here).

## 2. Candidates, estimated on the measured tables

Probes per lookup (all lookups, the first probes included), simulated on
every lookup of the runs above (`lkstat.rs` slots 19-45):

| layout | guess + binary search | bracket, 2 / 4 / 8 end probes | proportional interpolation, 4 | hybrid (end probes, then proportional) | window (bounds from both ends, then binary) |
|---|---:|---:|---:|---:|---:|
| contiguous (sweep mode, large/mixed) | 1.8-4.1 | 1.8-2.0 / same / same | 1.8-2.0 | 1.8-2.0 | 2.6-3.0 |
| evac-mode sweeps, large 128 | 5.1 | 3.70 / 2.34 / 2.35 | 2.51 | 2.34 | 7.8 |
| evac-mode sweeps, other | 2.7-4.4 | 2.2-3.0 / 1.9-2.3 / same | 1.9-2.4 | 1.9-2.3 | 3.7-5.8 |
| hog | 11.8 | 2.09 / 2.04 / 2.05 | 2.09 | 2.04 | 2.24 |
| 2-4 processes interleaved | 8.4-10.5 | 5.2-7.0 / 6.2-9.0 / 8.5-12.7 | 5.1-7.5 | 5.3-7.8 | 6.7-8.8 |

- (a) the guess corrected by a probe walk around it: the distance is the
  number of holes below the page (mean 12-143, up to 3474): a unit-step
  walk is out; the jump by the page distance from above (the bracket's
  "guess from above") is (a) done right: one probe per run of holes.
- (b) a one- or two-entry cache of the last page: 99.8 % / 99.9 % of the
  found lookups hit it in a single process (references cluster). But
  `find_page(c, w, ftp)` has no state: a cache is a new argument through
  all ten call sites and their proofs (the marker, update, slide, fused
  slide, evacuation, finalizers, generational scan), or a field of `Ctx`
  (built by `entry::derive`: excluded). Kept as the next step if the
  remaining lookup cost matters (section 7).
- (c) an index built by the collector: no memory it owns is provably
  unused (the mark stack's entries above `sp` are free only while the
  marker runs and the lookups happen during it; the line words are the
  glue's, every word used by the statement, E-clauses), and again
  `find_page` could not receive it without a signature change.
- (d) the binary search restricted to a window: bounded from page 0 and
  the last page, it is no better than the plain search on holes (the
  window spans all the holes).

Chosen after measuring (section 4): probes alone are the wrong metric. A
binary-search iteration costs about 10 instructions, a probe at the
bracket's end with its narrowing 20-30, the out-of-line call and its
register traffic 15-25. So the committed search decides a word outside
the heap with two end-page reads (the large, layout-dependent win),
spends the two guess probes only where holes are few (span at most 1.25x
the pages: the evacuate-mode single heap), and otherwise leaves the work
to the binary search.

## 3. What is proved

`src/pbracket.rs` [proved, 64 and 32 bits, with and without the host
features]: `lemma_spread` (pages `j <= k` are at least `k - j` pages
apart, from `fpages_ok`); `lemma_below` / `lemma_above` (a probe above the
word excludes the pages below `m - e` when `e * pb >= fs(m) - w`, one
below it the pages from `m + d + 1` when `w - fs(m) < (d + 1) * pb`);
`lemma_quot`; `page_shift` / `quot` (the quotient as a shift for 4 KB and
32 KB pages, vstd `lemma_usize_shr_is_div`; other sizes: no guesses);
`narrow` (one probe: the page holds the word, or the bracket narrowed);
`find_bracket` (the contract of `space::find_page`). `space::find_page`
calls it after the guess missed when `page-bracket` is set and
`#[cfg_attr(feature = "page-bracket", inline(always))]` keeps
`find_page` inlined on hosts; its `ensures` and every statement are
unchanged. No `assume`, `admit`, `external_body`, no TRUSTED.toml change
(the audit's 3 entries), no rlimit raised.

Checks: `verified/gc/check.sh` all sections green: 873 verified, 0
errors in each of gc, gc-host, gc32, gc32-host (858 before: +15); audit;
tests 39 per width (`tests/lookup.rs` new: `find_page` and `find_bracket`
against a linear scan on contiguous, holed, interleaved and clustered
tables, page sizes 4 KB, 32 KB and other); nopanic. Seed and crate-name
stress (`gc-generational/bench_crate.sh`: widths 64 and 32, crate names
lib, toit_gc, zzz, Z3 seeds 0-3: 24 runs, `logs/bench.log`): 0 failures
anywhere; share of the 30 M limit: `find_bracket` 5.6-14.0 %, `narrow`
1.3-1.6 %, `find_page` 0.6-0.7 %, the lemmas and helpers at most 0.1 %. `verified/check.sh --only verus,verus32,verus-cargo,
verus-gc,rlimit-margin,audit`: `logs/check-gate.log`.

## 4. The variants measured on the way

All verified; only their code differs. Million instructions per
collection (median of the collections at >= 90 % of the run's largest
live size, as EVACUATE.md 9.5; logs `logs/v1-*` .. `v5-*`, final
`logs/t-msrc-*`):

| variant | large 8 sweep, sweep mode | large 128 sweep, sweep mode | large 128 sweep, evac mode | mixed 128 sweep, evac mode | hog sweep | 2-4 interleaved heaps, GC total |
|---|---:|---:|---:|---:|---:|---:|
| base (guess, binary search) | 30.7 | 505.8 | 719.2 | 610.9 | 1081.6 / 880.5 | 100 % |
| v1 hybrid search out of line, replacing the guess | 71.5 | 1158.2 | 1248.3 | | | |
| v2 its first two probes inline (`find_page` went out of line) | 46.5 | 757.6 | 913.9 | | | |
| v3 `find_page` inline(always), the hybrid's miss path out of line | 33.0 | 542.8 | 733.0 | 476.1 | 648.5 | |
| v4 the guess unchanged, a 4-probe bracket loop cold behind it | 31.1 | 511.2 | 648.3 | 500.7 | 323.3 / 587.1 | +60-80 % |
| v5 v4 with a stop on dense holes | 31.1 | 511.2 | 740.5 | 591.3 | 721.3 | +60-90 % |
| **final**: end pages, two guesses only when holes are few | 31.1 | 511.2 | 676.8 | 460.7 | 349.4 | +23-35 % |

(The microbenchmark `scripts/zz_bench.rs`, `zzbench.sh`, 315 pages,
instructions per call with the caller's loop: base 39 / 121 / 121 on
contiguous / 1-in-20 holes / interleaved runs; v4 35 / 168 / 222; final
35 / 125 / 167.)

## 5. Results [measured]

Final code (a4af0c224 + 38f76ff6c, `logs/t-msrc-*`, `final-compare.txt`,
`final-multi.txt`), interleaved builds, 3 runs per mode (rust/gen 2),
pinned to one CPU each; **load average 23-72 on 32 hardware threads**:
instructions are the metric, thread CPU is noisy. Million instructions:

| workload | sweep, sweep mode | sweep, evac mode | evacuation (trace) | proved compaction (rust mode) | longest, evac policy (x C++ longest) | GC total, evac policy |
|---|---|---|---|---|---|---|
| large 8 | 30.7 -> 31.1 | 38.4 -> 41.2 | 59.0 -> 57.8 (28.6 -> 28.3) | 96.4 -> 96.5 | 59.4 -> 59.1 (1.63 -> 1.62) | 3044 -> 3163 |
| large 32 | 124.0 -> 125.3 | 139.0 -> 135.8 | 192.0 -> 191.9 (80.2 -> 81.5) | 385.3 -> 385.9 | 203.0 -> 203.1 (0.63) | 4350 -> 4222 |
| large 128 | 505.8 -> 511.2 | 719.2 -> 676.8 | 798.3 -> 798.8 (320.8 -> 326.1) | 1542.2 -> 1544.7 | 838.6 -> 839.1 (0.65) | 9978 -> 9432 |
| mixed 32 | 105.2 -> 86.1 | 119.2 -> 104.1 | 171.5 -> 149.9 (78.7 -> 69.0) | 291.9 -> 258.5 | 175.4 -> 153.0 (0.79 -> 0.69) | 3766 -> 3329 |
| mixed 128 | 440.6 -> 359.3 | 610.9 -> 460.7 | 767.4 -> 594.4 (351.4 -> 270.6) | 1176.2 -> 1047.0 | 778.8 -> 608.1 (0.88 -> 0.69) | 8762 -> 6664 |
| hog 3 | 1081.6 -> 349.4 | 880.5 -> 349.4 | (none) | 2146.7 -> 843.5 | 897.3 -> 364.9 (2.49 -> 1.01) | 11316 -> 5037 |

- The evacuate-mode penalty over the sweep mode: large 8 +25 % -> +32 %,
  large 32 +12 % -> +8 %, large 128 +42 % -> +32 %, mixed 32 +13 % -> +21 %,
  mixed 128 +39 % -> +28 % (the sweep mode gained too). It does not
  disappear: section 1's half that is not the lookup remains; at large 8
  the two guess probes cost more than they save (31 holes in 273 pages).
- The variation by layout: hog's two values per mode before (1081.6 or
  880.5, the guess's misses on words outside the heap) are one value now
  (349.4, all runs); mixed 32 evac had two values (119.2 / 124.5) and now
  has one.
- The longest pause of the evacuate policy (an evacuation on large and
  mixed) is unchanged on large (the evacuations' tables have no holes),
  12-22 % shorter on mixed; the small heap stays at 1.62x the C++ longest
  (its evacuation is update-bound, EVACUATE.md 9.5.4).
- Compaction and slide (`rust` mode, every collection a proved
  compaction): large within 0.2 %, mixed -11 %, hog -61 % (the update and
  slide look up every reference too).
- Several heaps interleaved (`progs/multi-load.toit`, 2-4 processes, sum
  over all processes' collections): GC +23-35 %, trace +27-42 %, longest
  +20-29 %. The guess hits 0-1 % there; every lookup pays the call and
  the two end-page reads, and the binary search is as long as before.

Tests: host sandbox ctests in the proved-collector modes with
`TOIT_SANDBOX_GC_VERIFY=1` (`SWEEP_MIN_KB=0`): **199/199** in each of
`rust-inplace-all`, `rust-sweep-all`, `rust-evacuate-all` (`logs/ctest-*.log`).

## 6. Devices

The device staticlib is byte-identical: `gc-generational/cmpcode.sh`
against 19d816fff, xtensa-esp32 and thumbv7m "identical after
normalization" (`logs/cmpcode.log`). Not enabled there, and it should not
be without a measurement: a device heap is a few to a few dozen 4 KB
pages, and the binary search over 16-64 pages is 4-6 iterations; the
guess (`page-guess`, also host-only) and this search would save a few of
them per miss at the price of code (`find_bracket` is about 0.9 KB of
x86-64; the device budget counts bytes) and of a call per miss. A device
measurement needs: cycles around the trace on the ESP32 or the C6
(`esp_cpu_get_cycle_count`; the host `GcStats::instructions` has no device
equivalent), the counting patch (plain Rust, works there) for the hit and
miss rates on device layouts (several processes' pages interleave in one
allocator: the case that regressed here), and the code size against the
staticlib budget. Until then the binary search is the right device code.

## 7. What remains

- **The multi-process regression.** Two fixes, both outside this
  branch's rules: (i) decide the outside-the-heap words inline, where the
  guess has already read page 0 (`pguess::guess_page` returning "below
  the heap" as an answer: no call for those words; costs a change of the
  inline hit path, measured to cost about 1 % per variant so far), and
  binary-search inline as before otherwise; (ii) per-collection state (a
  density flag, a last-page cache, or an index): a state argument through
  `find_page`'s ten call sites, or a `Ctx` field (a derive clause).
- The half of the evacuate-mode penalty that is not the lookup (the sweep
  mode's sweeps do twice the lookups and trace in fewer instructions).
- A last-page cache (2b, 99.8 % hits on single heaps) if the remaining
  lookup cost matters.
- Device measurement (section 6).

## 8. Checks of this stage

- `verified/gc/check.sh`: all sections green (section 3).
- `verified/check.sh --only verus,verus32,verus-cargo,verus-gc,rlimit-margin,audit`:
  `logs/check-gate.log`.
- Seed and crate-name stress: `logs/bench.log`.
- Device identity: `logs/cmpcode.log`.
- Host sandbox ctests (`ctest -R ^tests/sandbox/`, build `host-rgc`:
  `TOIT_SANDBOX_RUST_GC`, `_SWEEP`, `_EVACUATE`, release, host features
  incl. `page-bracket`), `TOIT_SANDBOX_GC_VERIFY=1`, modes
  `rust-inplace-all`, `rust-sweep-all`, `rust-evacuate-all`:
  `logs/ctest-*.log`.

## 9. Quiet-machine timings (copy of quiet-timings.md)


Builds: `build/msrc-before` (8bf6643ec: guess + binary search, "base")
and `build/msrc-after` (38f76ff6c: `page-bracket`, "bracket"), measurement
copies (E5 phase ticks, thread-local counters). Workloads
`progs/trusted-load.toit` large 8/32/128, mixed 32/128, hog 3. 5 runs per
mode and build, builds interleaved per run (`scripts/interleave.sh`), each
stream pinned to its own CPU (sweep CPU 4, evacuate 6, proved compaction 8,
C++ 10; 4 streams at once). C++ modes (`gen`: generational, its old-space
collections; `genc`: every old-space collection compacting) run on the
base build only (the C++ collector does not use the crate). **Load average
7.7-17.9 (median 11.7) on 32 hardware threads** over the series, 4 of it
mine; no rise beyond that, no run flagged. Logs `logs/t-msrc-*-Q1..Q3`,
`logs/q4-gen`; medians `logs/quiet-medians.txt`, `logs/wall-medians.txt`
(`scripts/quiet.awk`).

Per collection, medians (collections at >= 90 % of the run's largest live
size, then over the 5 runs): **Minstr / thread-CPU ms**, base -> bracket:

| workload | sweep (sweep policy) | evacuation (evac policy) | proved compaction | C++ compaction | C++ mark-sweep |
|---|---|---|---|---|---|
| large 8 | 30.7/4.5 -> 31.1/3.8 | 59.0/6.2 -> 57.8/5.8 | 96.4/8.0 -> 96.5/6.3 | 80.4/6.7 | 36.2/3.8 |
| large 32 | 124.0/17.7 -> 125.3/18.6 | 192.0/21.3 -> 191.9/21.2 | 385.3/26.9 -> 385.9/28.0 | 323.5/24.3 | 86.5/7.8 |
| large 128 | 505.8/61.4 -> 511.2/65.8 | 798.3/103.6 -> 798.8/84.5 | 1542.2/140.1 -> 1544.7/123.9 | 1288.7/115.7 | 346.4/32.1 |
| mixed 32 | 105.2/8.6 -> 90.1/7.5 | 181.8/16.0 -> 149.9/15.1 | 297.2/20.9 -> 262.4/16.4 | 221.9/28.5 | 76.2/9.5 |
| mixed 128 | 440.6/30.8 -> 359.3/33.2 | 715.3/86.1 -> 594.4/58.3 | 1229.1/72.0 -> 1047.0/61.2 | 882.4/88.1 | 72.6/9.1 |
| hog 3 | 1081.6/105.5 -> 349.4/74.5 | (none) | 2348.0/156.4 -> 843.5/93.9 | 305.6/53.3 | 129.5/20.1 |

The evacuate policy's longest collection against the C++ collector's
longest (generational; its longest is a compaction except at large 8, a
mark-sweep): **instruction ratio | thread-CPU ratio**, base -> bracket:

| workload | evac longest Minstr/ms | C++ longest Minstr/ms | instructions | thread CPU |
|---|---|---|---|---|
| large 8 | 59.4/9.2 -> 59.1/9.3 | 36.4/3.8 | 1.63 -> 1.62 | 2.42 -> 2.45 |
| large 32 | 203.0/28.0 -> 203.1/27.5 | 324.4/26.2 | 0.63 -> 0.63 | 1.07 -> 1.05 |
| large 128 | 838.6/118.2 -> 839.1/103.2 | 1289.8/98.3 | 0.65 -> 0.65 | 1.20 -> 1.05 |
| mixed 32 | 186.1/17.6 -> 153.0/15.6 | 222.3/30.5 | 0.84 -> 0.69 | 0.58 -> 0.51 |
| mixed 128 | 727.3/99.6 -> 608.1/66.8 | 883.2/82.3 | 0.82 -> 0.69 | 1.21 -> 0.81 |
| hog 3 | 1099.7/163.1 -> 364.9/87.5 | 360.5/64.0 | 3.05 -> 1.01 | 2.55 -> 1.37 |

GC per run (all collections, Minstr / thread-CPU ms) and wall ms of the
whole run (median), base -> bracket; C++ generational for reference:

| workload | sweep policy | evacuate policy | proved compaction every time | C++ gen (wall) |
|---|---|---|---|---|
| large 8 | 2372/297 -> 2387/280 (wall 819 -> 792) | 3038/357 -> 3163/326 (960 -> 865) | 6646/579 -> 6637/444 (1286 -> 1031) | 302/8 (471) |
| large 32 | 4070/536 -> 4016/464 (1320 -> 1205) | 4350/443 -> 4222/453 (1039 -> 1072) | 9676/686 -> 9568/731 (1424 -> 1524) | 1477/44 (653) |
| large 128 | 9749/1023 -> 9302/1056 (2389 -> 2517) | 10173/1237 -> 9432/1087 (2686 -> 2417) | 18768/1542 -> 18009/1492 (3270 -> 3175) | 7016/159 (1592) |
| mixed 32 | 3460/290 -> 2968/245 | 3975/321 -> 3329/304 (1157 -> 1148) | 8860/611 -> 7784/520 | 2314/92 (1230) |
| mixed 128 | 7466/544 -> 6049/535 (1980 -> 1938) | 8176/940 -> 6664/696 (2936 -> 2421) | 15935/1117 -> 13225/871 (3056 -> 2411) | 6280/183 (1878) |
| hog 3 | 13793/1447 -> 5037/939 (2276 -> 1640) | 13793/1813 -> 5037/1041 (2782 -> 1910) | 30990/2198 -> 12852/1377 (2971 -> 2178) | 14364/194 (2676) |

*Correction (2026-12-15, TIME.md, branch gc/time-study):* two
yardsticks in the tables above are wrong. (1) The "C++ mark-sweep" column
is the largest growth-phase mark-sweep of the C++ collector, at 6.6 /
15.9 / 63.7 / 15.8 / 15.8 / 99 MB live, not at the row's live size (where
the C++ compacts); at equal live size a forced C++ mark-sweep costs 36.2 /
147.0 / 580.5 / 98.0 / 386.4 / 168.3 Minstr, and the proved sweep is
0.85-0.93x of it in instructions, 0.6-1.2x in cycles (hog 2.1x). So the
proved sweep is NOT 1.4-1.5x (large) or 5-6x (mixed) a C++ mark-sweep.
(2) The "C++ gen" GC thread CPU (8 / 44 / 159 / 92 / 183 / 194 ms) is its
old-space collections only; with its scavenges it is 81 / 256 / 1039 / 467
/ 1178 / 2521 ms per run (loaded machine), and the proved sweep policy's
total GC is 5.8 / 2.8 / 1.41 / 0.99 / 0.87 / 0.59x the C++'s in cycles,
not 1.4-13x. The IPC reading below compares collections of different
kinds; at equal live size the proved code's IPC is the C++'s or higher.


Reading: time ratios against the C++ collector are worse than the
instruction ratios on the small and the large heaps (large 8: 1.62x in
instructions, 2.4x in thread CPU; large 32/128: 0.63-0.65x instructions,
1.05-1.20x time): the proved code runs at fewer instructions per cycle
than the C++ (about 6.5 against 9.6 Minstr per ms at large 8): branchy
per-word code, bitmap reads. On mixed the proved evacuation is shorter in
both (0.51-0.81x with the bracket). The proved GC totals per run stay
1.4-13x the C++ generational collector's thread CPU (its scavenges are
cheap; every proved collection is a full one).

## 10. The inline-decision variant (measured, reverted)

d9c6481ea / 81c51fc5c (reverted by cca651b09, a12d99580): the guess plus words outside the heap decided inline, else the inline binary search from the bracket the guess leaves. Proved (876 verified in each configuration; device identical once the device path kept its statements). Measured (logs/fix-compare.txt): interleaved heaps +0.3..+3.7 % (4 mixed -8 %), mixed -8..-23 %, hog -76..-79 %, but contiguous large heaps +5..+12 % per collection (larger inline code on every hit). Neither variant meets all three criteria without per-collection state.

*Per-collection state (2026-12-15, branch `gc/outside-words`, TIME.md
section 11):* the host feature `page-bounds` (`src/plk.rs`) gives the
lookups that state as an explicit argument computed by the collection
from its checked table (`Lk`: the bounds of the pages, the page size's
log2, the kind of search; `lk_ok` ties it to the table; not a `Ctx`
field, no derive clause). A word outside the bounds is decided by two
compares; contiguous tables: the quotient (no table read); tables where
the guess finds at least half the pages: the guess from the lower bound
checked against the table, the bracket on a miss; otherwise the binary
search inline. Measured against the three criteria (instructions;
`gc-time-study/outside-words/logs/compare-final*.txt`): contiguous heaps
+0.7..+1.0 % per collection (met at the edge); several interleaved heaps
-0.7..+1.8 % against the guess and the binary search before
`page-bracket` (met; mixed -11 %; -21..-25 % against `page-bracket`);
single heaps: mixed -10..-12 %, hog -57..-61 % against `page-bracket`
(kept and enlarged). The trade-off is resolved for those criteria; the
price is on single heaps with holes (the evacuate policy's sweeps of the
large heaps, +5..+8 %), where few words are outside and the bounds and
the dispatch are pure cost. Five variants were measured (TIME.md 11.4):
at this level every compare per lookup is about 1.5 % of the trace and
the inliner's choices decide as much as the code. The last-page cache
was not tried: after the bounds the remaining lookups of single heaps are
guess hits (one table read), which a cache would not make cheaper.
