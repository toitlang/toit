# The page lookup without the contiguity assumption (host feature `page-bracket`)

Branch `gc/page-lookup` from `gc/evacuate-e5` 8bf6643ec (a SIDE branch:
it carries the proposed, unapproved sweeping and evacuating glue; nothing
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
