# The longest pause: what the proved compaction is made of, and how to bring it to the C++ collector's level

Branch `gc/pause-design` from `gc/sweep-s1` 668b0345d (a SIDE branch: it
carries the sweep's then proposed (in force since 2026-12-19) trusted text; nothing here reaches
the main line without the owner). Hosts only; the device code is unchanged
(section 5.3). Copy: `opentoit-sandbox-artifacts/gc-pause/README.md`;
scripts, logs, the measurement-only patch and the prototypes in the same
directory (`scripts/`, `logs/`, `callgrind/`).

Tags: **[measured]** in this stage (script and log named); **[proved]**
checked by Verus at 64 and 32 bits on this branch; **[read]** read in the
code; **[estimate]** mine, with its assumptions; **[prototype]** an
unverified build of the measurement copy, measured.

## 0. Short version

**Status after stage P2 (sections 8 and 9)**: the fused update + slide is
PROVED (`src/fslide.rs`, host-only feature `fused-slide`; 690 verified in
each of the four configurations). Measured: update + slide -16..-21 % in
instructions, the compaction -8..-12 %; the sweep policy's longest pause
1.25x (large 32, large 128) and 1.40x / 1.44x (mixed 32 / 128) the C++
longest in instructions; in thread CPU time the compaction is 0.9-1.2x
the C++ compaction (loaded machine). The placement (444 M against the
C++'s 25 at 105.6 MB) is the remaining gap; section 9 says why no
statement-preserving placement avoids its per-object size decode.

- **The yardstick.** On these workloads the C++ collector's longest pause
  IS its compacting old-space collection: its longest collection costs
  1297 / 326 / 887 / 223 million instructions at large 128 / large 32 /
  mixed 128 / mixed 32, and a forced C++ compaction 1296 / 325 / 887 / 223
  (section 3). (At large 8 its longest, 36, is not a compaction.)
- **The proved compaction against it, per phase** (instructions, section
  2.1): at 105.6 MB live the proved compaction is 1776 M (trace 338,
  placement 444, update 398, slide 595), the C++ compaction 1296 M (mark
  528, destinations 25, one move-and-fix pass 743). The proved TRACE is
  cheaper than the C++ mark (0.64x); the gap is the PLACEMENT (444 against
  25: 18x, 126 instructions per object against 7) and the two passes update
  + slide (993 against 743: 1.34x). On mixed 128: placement 269 against 24,
  update + slide 725 against 527, trace 373 against 336.
- **What the time is made of** (callgrind by source file, section 2.3):
  per object and pass the walk of the bitmap, the header decode (done three
  times per object: 17 % of the three phases), the destination (line word +
  SWAR popcount: popcount alone 12 % of update + slide), the page lookup
  (12-25 %; its division was the largest single latency), and in the slide
  the copy. Per-object overhead, not per-word work, dominates: objects
  average 4-5 words.
- **Avoidable work found** (section 2.5): (1) three passes over the live
  objects where two would do: the update and the slide can be one pass
  (the C++'s structure); (2) a 10-40-cycle division per reference in the
  page guess; (3) an unmoved prefix: 1.5-16 % of the live words after a
  compaction-every-time history, but **20-64 % (median) in the compactions
  the sweep policy triggers**: the unmoved objects are exactly a dense
  prefix of the heap (prefix share = unmoved share). Self-copies and
  unchanged writes are cheap per word, so skipping them gains nothing
  measurable (prototype); skipping the whole prefix in the placement and
  the slide would (option a2).
- **Implemented and proved: `page-shift`** (section 5): the page guess's
  quotient by a shift instead of a division, a host-only crate feature;
  676 verified items in each of the four configurations, no assume,
  external_body, trusted item or rlimit change, the device staticlib
  identical. Gain [measured]: the compaction's thread CPU time -5..-10 %
  (finish -8..-13 %, trace -3..-14 %), instructions -1.5..-5.6 %. Real but
  modest: alone it does not close the gap.
- **The strongest statement-preserving lever is option (d), the fused
  update + slide** [prototype]: update + slide -15..-19 % instructions,
  -21..-34 % thread CPU time; with it the sweep policy's longest pause is
  1.26x / 1.25x / 1.44x / 1.40x the C++ collector's longest in
  instructions (from 1.45x / 1.44x / 1.61x / 1.58x), and in thread CPU
  time about at par (0.8-1.3x, a loaded machine). Proof: one new module,
  3-6 agent-days [estimate].
- **Policy alone cannot bound the longest pause** (section 4b): a
  compaction, whenever it happens, is the longest pause (higher thresholds
  make it slightly longer); only no compaction at all keeps the longest
  pause at 0.35-0.37x of a compaction, at 1.3-1.5x the pages.
- **Recommendation** (section 6): P1 page-shift (done) -> P2 the fused
  update + slide (proof, cheap) -> measure on a quiet machine; if the
  longest pause is then still above the C++'s on the mixed workloads (in
  time; in instructions it will be), P3 partial evacuation of the sparsest
  pages (option c, 3-6 agent-weeks plus glue), estimated 0.6x (large) and
  0.8-0.86x (mixed) of the C++ compaction, bounded by mark + update +
  sweep regardless of fragmentation. Abandon criteria in 6.3.

*Note (2026-12-15, TIME.md, branch gc/time-study):* the longest-pause
yardstick here is right: re-measured with hardware counters, the C++
collector's longest collection is its compaction on every workload but
large 8, and at equal live size its forced mark-sweep costs 0.45-0.55x its
compaction in cycles (as section 3 says). Two things this document did not
weigh: the C++ collector's typical collection is a scavenge (66-87 % of its
GC cycles per run), and in cycles (not instructions) the proved trace is
cheaper than the C++ mark at equal live size (large 128: 185 against 283
Mcycles). TIME.md sections 2-4.


## 1. Method

Measurement copy `build/msrc` (git archive of the branch head) with the
measurement-only patch `scripts/pause-phases.patch` (never committed):
the previous stage's phase ticks, now also reading the user-instruction
counter (`GcStats::instructions`, perf) at every tick: check, trace,
placement, update of the heap, update of the roots, slide, node update;
counters in the update and slide (reference slots, changed slots, objects,
words, unmoved objects and words, the position of the first moved object,
pages with a moved object; a static array in the crate, about +1 % to the
update's instructions); the C++ old-space collection's mark, destinations
and finish with the instruction counter, the compaction's move-and-fix
pass separately with moved/unmoved objects, and a knob `TOIT_GC_FORCE=c|s`
(force the C++ decision). Host build `TOIT_SANDBOX_RUST_GC`, `_SWEEP`,
`TOIT_SANDBOX_GC_PROTOTYPES` with the host features (1024-entry mark stack,
page guess). Workloads `gc-tail-nursery/progs/trusted-load.toit` large 8 /
32 / 128 and mixed 32 / 128 (6.6 / 26.4 / 105.6 MB and 19.4 / 77.3 MB
live), modes `rust` (`rust-inplace-all`: a compaction every time), `sweep`
(`rust-sweep-all`, waste divisor D = 8), `sweep6/4/3`, `sweep-nw` (D = 0:
no waste trigger), `gen` (the C++ generational collector), `genc` (the
same, every old-space collection a compaction). Per run the median over
the collections at >= 90 % of the run's largest live size, then the median
over the runs (3 runs in `logs/m1`, 5-7 interleaved runs in `logs/t1-t3`;
`scripts/measure.sh`, `interleave.sh`, `summarize.awk`, `times.awk`).
Callgrind of one run each (`callgrind/`, large 32 4 rounds, collection
only: `--toggle-collect`), split by the source file the inlined
instructions come from (`scripts/cgsum.sh`). **Instruction counts are the
primary metric** (they do not depend on the load; load average 7-25
during this stage, no idle core); thread CPU times are reported with
their spread, and section 2.4 says why they matter anyway.

## 2. Where the compaction's time goes

### 2.1 Per phase, proved against C++ (million instructions per compaction) [measured]

`logs/m1/summary.txt` (proved: tables P; C++: C):

| workload | live MB | trace | placement | update | slide | proved total | C++ mark | C++ dest | C++ move+fix | C++ total | ratio |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| large 8 | 6.6 | 21.2 | 28.1 | 24.5 | 36.8 | 110.1 | 32.9 | 1.6 | 46.2 | 80.8 | 1.36 |
| large 32 | 26.4 | 84.6 | 111.8 | 98.5 | 147.8 | 442.7 | 133.8 | 6.1 | 185.3 | 325.3 | 1.36 |
| large 128 | 105.6 | 338.3 | 444.0 | 398.3 | 595.1 | 1775.8 | 528.1 | 24.5 | 742.9 | 1295.7 | 1.37 |
| mixed 32 | 19.4 | 88.0 | 67.5 | 90.7 | 85.4 | 331.6 | 84.0 | 7.3 | 131.6 | 223.0 | 1.49 |
| mixed 128 | 77.3 | 372.7 | 268.8 | 383.8 | 340.8 | 1366.3 | 335.9 | 23.9 | 526.5 | 886.6 | 1.54 |

(Totals include the page-table check, the root and node updates: below
0.1 M each.) The per-phase gap at 105.6 MB: trace -190, placement +420,
update + slide against move + fix +250; at 77.3 MB (mixed): trace +37,
placement +245, update + slide +198.

Per object (large 128: 3.51 M objects of 3.9 words on average, one heap
reference per object: the live set is a tree): trace 96, placement 126,
update 113, slide 170 instructions; the C++: mark 150, destinations 7, move
and fix 212. The C++ walks the live objects once after marking; the proved
compaction three times.

### 2.2 Inside the phases (callgrind, self cost by source file) [measured]

`callgrind/rust-large32.out` (all compactions of a large 32 4 run, 4.46 G
instructions; Minstr and share of the phase):

| phase | total | bitmap walk (`mark.rs`) | header decode (`layout.rs`) | popcount (`pop.rs`) | page lookup (`pguess.rs`, `space.rs`) | dest (`dest.rs`) | own code | word reads/writes (`lib.rs`, ptr) |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| placement | 966 | 235 (24 %) | 217 (22 %) | 35 (4 %) | - | - | 441 (46 %): lines, fill bits, line words | 37 (4 %) |
| update | 1101 | 107 (10 %) | 192 (17 %) | 211 (19 %) | 272 (25 %) | 68 (6 %) | 174 (16 %), incl. about 25 of counters | 78 (7 %) |
| slide | 1437 | 96 (7 %) | 207 (14 %) | 194 (14 %) | 178 (12 %) | 59 (4 %) | 507 (35 %): copy loop, tops, stack test | 195 (14 %) |
| trace | 951 | 331 (35 %) | 77 (8 %) | - | 445 (47 %) | - | - | 91 (10 %) |

The hottest single source line of the whole collection was the page
guess's division `(w - s0) / pb` (256 M instructions, 5.7 %; and in cycles
far more: a 64-bit division takes 10-40 cycles). The C++ (callgrind
`genc-large32.out`, all old-space collections of the same run, 359 M):
`CompactingVisitor::visit` (walk and move) 73, `HeapObject::size` +
`instance_size_for` (header decode, once per object) 76, `roots_do` 39,
`FixPointersVisitor::do_roots` 39 and `__popcountdi2` 30 (pointer fixing:
the destination per reference from its line and a popcount, a libgcc call
on this x86-64 build), marking (`MarkingVisitor`, `MarkingStack`,
overflow) 87, `calculate_object_destinations` 2.4.

So, per phase, where the proved compaction does more than the C++:
- **destinations**: the C++ computes them per 32-word line from the mark
  bits its marker set for every word of a live object (2.4 M); the proved
  placement decodes every object's header and sets its bits (the proved
  marker sets start bits only) and places it (126 instructions per
  object);
- **pointer fixing and moving**: the same work per reference (line word +
  popcount) in both, but the proved compaction does it in two walks (each
  with its bitmap walk and header decode: about 60 instructions per object
  and walk), and recomputes the destination of each moved object in the
  slide (`dest_of` + the page of the destination);
- **page lookups**: the C++ computes the metadata address of a pointer by
  masking; the proved code looks the page up (a guess checked against the
  page table, with a division before this stage).

### 2.3 Does it do avoidable work? [measured]

`logs/m1/summary.txt` tables P and W:

| workload | unmoved words, compaction every time | unmoved words in the sweep policy's compactions (median / max) | prefix share (median / max) | changed reference slots |
|---|---:|---:|---:|---:|
| large 8 | 16 % | 5 % / 64 % | 5 % / 64 % | 85 % |
| large 32 | 1.5 % | 64 % / 65 % | 65 % / 65 % | 100 % |
| large 128 | 1.5 % | 42 % / 64 % | 42 % / 65 % | 100 % |
| mixed 32 | 2.0 % | 20 % / 51 % | 20 % / 51 % | 100 % |
| mixed 128 | 2.1 % | 20 % / 51 % | 20 % / 52 % | 100 % |

("Prefix" = the linear position of the first moved object, as a share of
the live words.) Reading:
1. **Three passes where two would do.** The update and the slide visit
   the same objects in the same order; a reference's new value depends on
   the mark bits and line words only, never on the heap, so each object's
   slots can be translated while it is copied (the C++'s move-and-fix).
   Measured as prototype b3 (section 4d).
2. **Recomputed destinations**: each moved object's destination is
   computed once per reference to it (update) and once more in the slide
   (with a page lookup of the destination). With fusion the second stays
   (it is the copy's target); the slide's page lookup can follow the
   monotone destination cursor (prototype b1: no gain in instructions after
   page-shift; not pursued).
3. **The unmoved prefix**: after a compaction-every-time history almost
   everything moves (a compaction moves everything after the first hole,
   and the replaced 1/64 of the live set puts holes everywhere). In the
   sweep policy's compactions 20-64 % of the live words do not move, and
   they are exactly a prefix: the policy compacts a heap whose early pages
   were compacted before and only swept since. Skipping the self-copy of
   unmoved objects and the write of unchanged slots (prototype b1: the
   slide's copy loop starts at the end when the destination is the source;
   the update writes only changed words) gained nothing (slide +1..4 %,
   longest pause +1.7 % in instructions): a 4-word copy is cheap next to
   the per-object walk, decode and destination. What would pay is not to
   visit the prefix at all in the placement and the slide (option a2).
4. **Updating references on pages nothing moved on**: the references into
   the prefix still pay a destination (about 45 instructions with the
   lookup); saved only by a prefix test before the lookup (part of a2).
5. **The C++ compaction moves everything** (14-113 unmoved objects of
   0.2-3.5 M): its heap is swept with free-list allocation between
   compactions, so it has no dense prefix; it skips the memmove of an
   unmoved object but still fixes its pointers.

### 2.4 Time [measured]

Thread CPU ms per compaction (median over runs [minimum]); `logs/m1`
(3 runs, load about 8), `logs/t1` (5 interleaved runs, load 8-12),
`logs/t3` (7 interleaved runs, load 20-25):

| workload | proved (m1) | C++ compaction (m1) | proved b0 (t1) | b1a: page shift (t1) | C++ (t1) |
|---|---:|---:|---:|---:|---:|
| large 8 | 7.5 [6.6] | 6.4 [6.3] | 9.2 [8.8] | 8.7 [8.0] | 7.1 [6.9] |
| large 32 | 32.8 [31.7] | 25.9 [25.4] | 49.1 [35.4] | 35.4 [34.1] | 30.5 [27.5] |
| large 128 | 133.3 [123.3] | 126.5 [102.7] | 153.0 [132.2] | 143.0 [134.6] | 142.4 [103.7] |
| mixed 32 | 22.2 [21.8] | 19.1 [18.8] | 22.8 [22.5] | 21.1 [20.6] | 20.4 [19.5] |
| mixed 128 | 83.5 [75.6] | 72.9 [70.3] | 87.8 [85.0] | 79.4 [76.4] | 77.9 [72.5] |

**The instruction ratio overstates the time ratio**: the proved code
executes 1.2-1.3x more instructions per second than the C++ (no virtual
calls, no libgcc popcount, short loops; its one high-latency instruction
was the division). In time the proved compaction was 1.05-1.27x the C++
compaction before this stage (m1 medians), against 1.36-1.54x in
instructions. The gate of SWEEP.md 9.5.1 compared longest pauses in
instructions (1.42-1.59x) and in wall time (1.20-1.40x); both remain
valid yardsticks, but the owner's criterion ("performance acceptable") is
time: **quiet-machine time measurements are needed before the last
decision** (section 6).

## 3. The yardstick: the C++ collector's own worst case [measured]

`logs/m1`, `logs/t3` (tables R and C; longest = GCSTATS' longest
collection of the main process; Minstr):

| workload | C++ longest (gen) | C++ forced compaction (genc, per collection) | C++ old-space collections (compacting) [SWEEP.md 9.5] | proved longest, sweep policy | ratio |
|---|---:|---:|---|---:|---:|
| large 8 | 36.4 | 80.8 | 9 (1) | 117.2 | 3.2 |
| large 32 | 326.1 | 325.3 | 11 (2) | 470.4 | 1.44 |
| large 128 | 1296.8 | 1295.7 | 13 (2) | 1885.2 | 1.45 |
| mixed 32 | 223.3 | 223.0 | 13 (4) | 340-352 | 1.52-1.58 |
| mixed 128 | 887.4 | 886.6 | 13 (4) | 1377-1433 | 1.55-1.61 |

The C++ generational collector's longest pause on the 26-106 MB heaps is
exactly a compacting old-space collection (its unforced decision compacts
2-4 of 13 old-space collections; its mark-sweep costs about half, SWEEP.md
1.1). So "the C++ collector's level" means: the proved full compaction (or
whatever replaces it as the longest pause) at or below the C++ compaction.
At 6.6 MB the C++'s longest is not a compaction (36 M); there the proved
policy's minimum-size compactions are the longest (a small heap: 117 M,
about 10 ms).

## 4. Options

Estimates are for the sweep policy's longest pause (the waste compaction)
unless said otherwise; "x C++" = against the C++ longest of section 3.

### a. Cheap wins inside the existing algorithm (statements unchanged)

| change | measured / estimated gain | proof | status |
|---|---|---|---|
| a1. page guess by shift (`page-shift`) | compaction time -7..-10 %, instructions -1.5..-5.6 % (b1p, section 5.2); the marker and the sweep gain too | trivial: the quotient proved equal by bit vector | **done, proved** |
| a1'. skip self-copy of unmoved objects; write only changed slots; destination-page cursor in the slide | none in instructions (b1 against b1a: +1..+4 % slide, +1.7 % longest) | small | dropped |
| a1''. hardware popcount (`-C target-feature=+popcnt` on x86-64 hosts) | LLVM recognized only the placement's inlined copy of the SWAR popcount (placement -1.4 %, b2); the update's and slide's copies (12 % of them) stay SWAR | none (build flag), but robust use needs `u32::count_ones`, which has no vstd specification (a trusted addition) | not pursued; the C++ side would gain as well (its popcount is a libgcc call, 8 % of its old-space GC) |
| a2. start the compaction at the first page with waste (the sweep's per-page live words tell where): pages before it keep their objects; no placement, no slide there; references into them need no destination | sweep-policy compactions: (placement + slide) x prefix share: -390..-600 M at large 128 (on top of P2: 1632 -> 1030-1240, 0.80-0.96x C++), -150 M at large 32 (0.79x), -120 M at mixed 128 (1.30x), -30 M at mixed 32 (1.27x) [estimate] | not cheap: the placement's statement (`pmap`, next fit from page 0) gets a start page (a copy of `places.rs` with a generalized `pst` base), the update and slide a prefix (new variants); stacks in the prefix are not shrunk (as in a sweep) | candidate for P3' (helps the large workloads only) |

The unmoved prefix is large only in the sweep policy's compactions; with
compaction every time (devices, small heaps) it is 1.5-16 %.

### b. Compacting less often or less at once: policy only (no proofs)

`logs/m1/summary.txt` table R (median over 3 runs; longest Minstr, peak
pages, total GC Minstr; D = the waste divisor: compact when the last
sweep's fillers reach 1/D of the kept pages; "off" = no waste trigger):

| workload | D = 8 (default) | D = 6 | D = 4 | D = 3 | off | compaction every time | C++ gen |
|---|---|---|---|---|---|---|---|
| large 128 longest / pages / GC | 1885 / 4943 / 10696 | 1869 / 4885 / 9412 | 2033 / 5796 / 9169 | 2100 / 6348 / 7870 | 695 / 7267 / 5435 | 1778 / 4228 / 21471 | 1297 / 4097 / 7023 |
| large 32 | 470 / 1241 / 4364 | 478 / 1295 / 4227 | 500 / 1437 / 3652 | 526 / 1611 / 3567 | 166 / 1848 / 2556 | 443 / 1057 / 11102 | 326 / 1065 / 1478 |
| large 8 | 117 / 315 / 2517 | 120 / 331 / 2381 | 125 / 366 / 2223 | 132 / 411 / 2147 | 42 / 492 / 1709 | 111 / 265 / 7614 | 36 / 273 / 302 |
| mixed 128 | 1433 / 3491 / 7954 | 1460 / 3746 / 7716 | 550 / 4150 / 5825 | 535 / 4642 / 4854 | 504 / 4642 / 4522 | 1367 / 3097 / 17663 | 887 / 4049 / 6289 |
| mixed 32 | 340 / 917 / 3454 | 355 / 943 / 3629 | 279 / 918 / 3207 | 382 / 1191 / 2919 | 128 / 1201 / 2654 | 332 / 777 / 9882 | 223 / 1249 / 2317 |

Reading: while any compaction happens late in a run, it is the longest
pause, and a higher threshold makes it slightly LONGER (more pages to walk:
1885 -> 2100 M at large 128), while total GC work falls (10.7 -> 7.9 G)
and peak pages grow (+28 %). The waste of the "replace 1/64" pattern
saturates at 33 % (mixed) and 42 % (large) of the kept pages: D = 3
avoided every waste compaction on mixed 128 (longest 535 M, a sweep, at
+33 % pages, 1.15x the C++'s pages), not on large. **No threshold bounds
the longest pause; only "never compact" does (0.35-0.37x of the policy's
compaction, 0.51-0.57x the C++'s longest) at 1.3-1.5x the pages of the
default policy (1.5-1.9x those of compaction every time)**, and on a heap with
a limit (devices, quotas) compaction is unavoidable. Compacting when the
program is idle cannot be measured on this benchmark (no idle time); it
hides a pause rather than bounding it, and is a reasonable device policy
(an idle point between events), not an answer to the worst case. Policy
recommendation: keep D = 8; consider D = 4-6 only for total GC work.

### c. Partial (evacuating) compaction

Move the objects of the sparsest pages (the sweep knows each page's live
words) into fresh pages, sweep the other pages, free the evacuated ones.
The pause: trace + one pass over all live objects updating references +
sweep of the kept pages + copy of the evacuated objects.

- **Estimate** [estimate; assumptions: 5-10 % of the live words evacuated;
  the map test per reference = page lookup + a per-page "evacuated" mark
  (e.g. in the `tused` table the call already writes) + one forwarding read
  for evacuated referents, about 70 % of today's update per reference;
  sweep cost from RSP (`logs/m1`, sweep total minus trace)]: large 128:
  317 (trace with page-shift) + 270 (update) + 130 (sweep) + 30-60 (copy)
  ~= 750-780 M = 0.58-0.60x the C++ compaction; mixed 128: 332 + 245 + 110
  + 30 ~= 720-760 M = 0.81-0.86x. Bounded by mark + update + sweep
  regardless of how fragmented the heap is; the waste left is that of the
  non-evacuated pages (the sweep's).
- **What is reusable** [read]: the abstract statement already is general:
  `inplace::ip_collected` = the copying collector's `collected_objs` over
  an arbitrary placement map (`ip_st`'s `tloc`, `addr2 = naddr(pl)`) plus
  `ip_pages` (kept pages with tops and sentinels); the sweep uses it with
  the identity placement and every page kept (`tn = nf`, freed pages with
  top 0). An evacuation fits the same shape: `tn = nf` with empty pages
  appended to the table as targets, evacuated pages ending with top 0. The
  bridge `bridge::lemma_spec_collection_core_ip_w` takes `ip_collected`,
  so no spec or bridge change [read; to be confirmed by the first proof].
  The update loops (`update_obj`, `update_heap`) are proved against the
  generic `uwords`/`updated` predicates over `naddr(pl)` for ANY `pl`; only
  `new_word` (and the `placed` precondition it needs: `lines_ok`, the
  line-word encoding of a SLIDING placement) is specific. So the update is
  reusable as a copy with `new_word` replaced by a forwarding-based map of
  the same postcondition. Not reusable: the slide (`place_ok`'s "never
  later" and "order preserving" are what its proof rests on: an evacuation
  to appended pages is later and does not keep the order) and the
  placement. The sweep of the kept pages reuses `sweep::sweep_page`; the
  tiling for the next minor collection reuses the sweep's
  `lemma_swept_otiled` (kept pages) and the dense tiling (target pages).
- **The new statement** (in the crate's vocabulary): a placement `pl`
  with: every marked object in a non-evacuated page at its own location;
  every marked object in an evacuated page at a location in a target page
  (index >= the first target), targets disjoint, within capacity, dense per
  target page; i.e. `place_ok` without its order and no-later conjuncts,
  plus identity outside the evacuated set. `ip_collected` and `fin_done`
  for that `pl`.
- **Cost** [estimate]: placement + evacuation copy with forwarding words
  600-900 lines, update copy with the new map 400 lines, sweep of kept
  pages + assembly into `ip_collected`/`fin_done`/tiling 800-1200 lines:
  3-6 agent-weeks; the glue (page selection, target pages, freeing) and its
  model-checker jobs 1-2 weeks. Risk: medium (the statement exists; the
  forwarding words in evacuated objects are new reasoning; the page
  selection must keep the quota rules).

### d. Single-pass or two-pass compaction

- **d1. Fuse the update into the slide** [prototype b3,
  `scripts/proto-b3-fused-slide.diff`: the slide translates each reference
  slot with the unchanged `update::new_word` while copying; `update_heap`
  not called]. Measured (`logs/t2`, `logs/t3`): update + slide 997 -> 805 M
  (large 128, -19 %), 247 -> 200 (large 32, -19 %), 61 -> 50 (large 8),
  723 -> 616 (mixed 128, -15 %), 176 -> 149 (mixed 32, -15 %); the
  compaction -8..-11 % in instructions; the finish phase -21..-34 % in
  thread CPU time (minimum over 7 runs: 64.1 -> 42.6 ms at large 128, 42.7
  -> 31.3 at mixed 128). The sweep policy's longest pause in instructions:
  1632 / 409 / 1276 / 313 M = **1.26x / 1.25x / 1.44x / 1.40x the C++
  longest** (from 1.45x / 1.44x / 1.61x / 1.58x). Heap verification
  (`TOIT_SANDBOX_GC_VERIFY=1`) passed on large 8 and mixed 8.
  Proof [estimate]: a new module (a fused `slide_obj` and `slide` loop):
  the state predicate is `slide::swords` with the not-yet-moved objects'
  words under the OLD map (`h.addr`) instead of the new one, so that
  `new_word`'s precondition `w == enc(h.addr, v)` holds when the word is
  read; `new_word`, `dest_of`, `lemma_before`, the stack shrinking and the
  tops are reused unchanged; the postcondition is `slide::slid` exactly, so
  `inplace::finish`'s callers are unchanged (a host-feature switch in
  `finish`, as `page-guess` in `find_page`). 600-900 lines, 3-6
  agent-days; risk: the fused `slide_obj`'s resource use (both invariants
  in one loop), mitigated by moving the per-word reasoning into lemmas.
  Also speeds up the minor collections (their slide dominates with 4 MB
  young, GENERATIONAL.md 15.5) and, if enabled there later, devices.
- **d2. Destinations during the mark** (the C++'s structure: the marker
  marks every word, destinations per 32-word line, no placement pass):
  removes most of the placement (444 -> about 30 M at large 128: -25 % of
  the compaction). But the proved placement's rule (next fit of the blocks
  of objects STARTING in a line) needs object starts, which an all-words
  bitmap loses: either a second bitmap (caller-supplied storage: a new
  derivation clause, a trusted addition) or a different placement rule;
  and the marker's bit invariant (`mark_base`: bits = starts of marked
  objects) is shared by the trace, weak maps, finalizers and the sweep.
  6-10 agent-weeks, high risk. Not before (c).
- **d3. Jonkers-style threading**: two passes over the heap with pointer
  reversal; needs a header-word encoding the C++ heap walkers and the
  tiling vocabulary do not have, and a statement per pass far from the
  existing ones. Not recommended.

### e. Generational interaction

With minor collections (GENERATIONAL.md 15.5) full collections are about
as frequent as the C++'s (17-19 per run, mostly while the live set is
built) and the old space changes slowly: the unmoved prefix measured in
the sweep policy's compactions (20-64 %) is that stability. Consequences:
(1) the minor collection IS `collect_ip` on the young pages, so page-shift
(done) and the fused pass (P2) shorten minor pauses directly; (2) for old
space, compacting only what got sparse (a2 or c) matches what changes;
(c) composes best with generations (evacuation targets are fresh pages,
like promotion), (3) the card scan over swept pages (SWEEP.md gate
criterion 3) is still unmeasured.

### f. Other findings

- **Measure time, not only instructions** (2.4): with page-shift and the
  cheap set (b1, measured in the same period as m1) the proved compaction
  took (large 128 / large 32 / large 8 / mixed 128 / mixed 32) 116.6 / 29.9 / 6.2 / 71.0 / 18.2 ms against the C++ compaction's
  126.5 / 25.9 / 6.4 / 72.9 / 19.1 ms (thread CPU, medians of 3): 0.92-1.15x.
  With the fused prototype (t3, loaded, minimum of 7) 114 / 39 / 11 / 73 /
  21 ms against 108 / 30 / 10 / 91 / 23 ms. The longest pause in TIME may
  already be at the C++'s level after P2 on most workloads; the remaining
  instruction gap (the placement) costs less time than its instruction
  count suggests.
- The C++'s own compaction could gain from a hardware popcount too (its
  `__popcountdi2` calls are 8 % of its old-space collection): a fair
  comparison keeps both at the same instruction set.

## 5. Implemented and proved: `page-shift`

### 5.1 The change [proved]

`src/pshift.rs` (new): `page_index(d, pb)` returns `d / pb`, by `d >> 15`
for 32 kB pages and `d >> 12` for 4 kB pages (each proved equal to the
quotient by `bit_vector`), else the division. `pguess::guess_page` uses it
under the crate feature `page-shift` (else its division as before); the
guess's postcondition did not change (and its result is the same number).
The feature is host-only: `verified/vmverify/staticlib` feature
`sandbox-gc-host` (chosen by `verified/CMakeLists.txt` for non-embedded
builds) now includes it; `check.sh`'s host configurations verify with it.
No statement changed, nothing trusted added, no rlimit raised.

### 5.2 Gain [measured]

Instructions per compaction (`logs/t3/b0` against `logs/t3/b1p`; b1p is
the measurement copy with this code): trace 338 -> 317 / 84.6 -> 79.3 /
372.7 -> 332.2 (large 128 / large 32 / mixed 128), update 398 -> 388,
slide unchanged; compaction 1776 -> 1750 (-1.5 %), 443 -> 436, 110 -> 109,
1366 -> 1290 (-5.6 %), 332 -> 326. The sweep policy's longest pause 1885 ->
1859 / 470 -> 464 / 117 -> 116 / 1433 -> 1410 / 352 -> 346. Thread CPU
time (`logs/t1`, 5 interleaved runs, load 8-12, the same quotient by
`trailing_zeros`, b1a): the compaction 153.0 -> 143.0 / 49.1 -> 35.4 /
9.2 -> 8.7 / 87.8 -> 79.4 / 22.8 -> 21.1 ms (medians; -5..-10 % except the
noisy large 32), the finish phase -8..-13 %; `logs/t3` (load 20-25,
minimum of 7) 151.9 -> 147.4, 51.2 -> 34.8, 11.8 -> 8.5, 96.5 -> 85.4,
25.9 -> 22.2 ms. The sweeps and the marker of every full collection gain
the same way (every reference the marker follows is looked up).

### 5.3 Checks

- `verified/gc/check.sh --only verus,verus32`: gc, gc-host, gc32, gc32-host
  676 verified, 0 errors each (was 673 at the base, SWEEP.md section 9.8).
- The device staticlib (`gc-generational/cmpcode.sh` against 668b0345d,
  `logs/p1/checks-cmpcode.log`): thumbv7m identical after normalization;
  xtensa identical with symbol names replaced (v0 back references); .text
  107174 / 120845 bytes as before.
- `verified/check.sh --only verus,verus32,verus-cargo,verus-gc,
  rlimit-margin,audit`: passed (`logs/p1/checks-gate.log`): gc / gc-host /
  gc32 / gc32-host 676 verified each; no function above 50 % of its limit
  (largest in gc: `fin::fin_node` 39.8 % at 32 bits, unchanged;
  `pshift::page_index` and `pguess::guess_page` are not in the top 10);
  the audit's escape-hatch counts unchanged.
- The measurement copy with this code (b1p) ran every measured workload
  (140 runs) and, with `TOIT_SANDBOX_GC_VERIFY=1` (the glue's heap check
  after each collection), large 8 and mixed 8 in the compacting and the
  sweeping mode without a finding. The host ctests were not re-run on this
  branch (the quotient is proved equal: no behaviour changed).
- Seed/name stress (`gc-generational/bench_crate.sh`, widths 64/32, names
  lib/toit_gc/zzz, seeds 0-3; the crate's default features, so
  `pshift::page_index` in every run, the switch in `guess_page` in
  check.sh's host configurations above): 24 runs, no failure anywhere;
  widest `places::lemma_inner_step` 17.5-41.1 % of its limit
  (`logs/p1/checks-bench.log`; the script's exit code 141 is `head` closing
  its pipe). For P2's risk: `slide::slide_obj` peaks at 26.4 %, `slide`
  at 20.1 %, `update::update_heap` at 12.5 %: a fused `slide_obj` has
  room under 50 % if the per-word reasoning moves into lemmas.

## 6. Recommendation

### 6.1 Path

1. **P1 (done): page-shift.** Proved, host-only, device code identical.
2. **P2 (done, section 8): the fused update + slide (d1)**, host feature. Was the cheapest
   remaining proof (3-6 agent-days), statement-preserving, measured -15..
   -19 % of update + slide instructions and -21..-34 % of their time;
   helps full collections, minor collections and later devices.
3. **Measure on a quiet machine** (an idle core pair, or `perf stat -e
   cycles` with the machine otherwise idle): the longest pause in time
   against the C++'s, sweep policy, the five workloads plus hog.
4. **P3: partial evacuation (c)** if, after P2, the longest pause in time
   is still above the C++'s on the mixed workloads, or if the owner's
   yardstick stays instructions; (a2) as the cheaper alternative if only
   the large workloads matter.

### 6.2 Expected longest pause (sweep policy) at the measured sizes

| stage | large 32 | large 128 | mixed 32 | mixed 128 | basis |
|---|---:|---:|---:|---:|---|
| base (Minstr, x C++) | 470 (1.44) | 1885 (1.45) | 352 (1.58) | 1433 (1.61) | measured (m1) |
| P1 page-shift | 464 (1.42) | 1859 (1.43) | 346 (1.55) | 1410 (1.59) | measured (t3, b1p) |
| P2 fused (proved) | 406 (1.25) | 1622 (1.25) | 313 (1.40) | 1277 (1.44) | measured (t4, b4; section 8) |
| P2 in thread CPU, x C++ compaction | about 1.3 | about 1.05 | about 0.9 | about 0.8 | prototype b3, minimum of 7 runs on a loaded machine (t3) |
| P3 evacuation | about 0.6-0.7 | about 0.58-0.60 | about 0.85 | 0.81-0.86 | estimate (4c) |
| P3' prefix start (a2) instead | about 0.8 | 0.80-0.96 | about 1.27 | about 1.30 | estimate (4a) |

### 6.3 Abandon criteria

- P2: stop if the proved fused pass gains less than 10 % of update + slide
  instructions on the benchmark (the prototype gains 15-19 %), or if its
  functions cannot be kept under 50 % of their resource limit within 6
  agent-days.
- P3 (c): build an unverified prototype first; stop if its pause exceeds
  0.9x the C++ compaction in instructions at 26-106 MB live, if the waste
  after evacuation reaches the trigger again within 3 full collections, or
  if the result cannot be stated as `ip_collected` with `tn = nf` (which
  would mean a bridge change).
- Policy: no more work for the worst case (it cannot bound it); revisit
  thresholds only for total GC work.

## 7. Checks and files

Files: `src/pshift.rs` and `src/fslide.rs` (new), `src/pguess.rs` and `src/inplace.rs` (the switches), `src/lib.rs`,
`Cargo.toml` (features `page-shift`, `fused-slide`), `check.sh` (host features),
`verified/vmverify/staticlib/Cargo.toml` (`sandbox-gc-host`). Artifacts
(`opentoit-sandbox-artifacts/gc-pause/`): `scripts/pause-phases.patch`
(measurement only), `scripts/proto-*.diff` and `*.b1.rs` (the prototypes
b1 and b3, never committed), `logs/m1` (all modes, 3 runs), `logs/b1`,
`logs/t1`-`t3` (interleaved variants), `callgrind/`, `logs/checks-*.log`.

Gate results: section 5.3.

## 8. Stage P2: the fused update and slide (`fused-slide`) [proved]

### 8.1 The change

`src/fslide.rs` (new):
- `fwords(c, h, mk, pl, fp, cur, js, sk)`: the slide's state
  (`slide::swords`) except that the objects not yet moved (after `cur`, and
  `js`'s words from `sk` on) hold their words under the OLD map `h.addr`
  (as `from_ok` gives them), not under the new one.
- `fused_word`: word `t` of a marked object read under the old map, and its
  new value: `update::new_word` (unchanged) for a reference slot (`lay.lo
  <= t < lay.hi`; its preconditions from `placed`: `slots_ok`, `black_ok`),
  the word itself for a raw word (`update::lemma_raw_any`). Ensures the
  word under the new map.
- `fslide_obj`: `slide::slide_obj` with the copy loop writing
  `fused_word`'s value at the destination; the stack shrinking, the
  destination page's top and the frame reasoning (`slide::lemma_before`,
  `lemma_one_obj`, `tiling::lemma_tops_ends_write`) as in the slide;
  `placed` is a precondition but hidden in the body (only `fused_word`
  unfolds it: with it visible the solver failed).
- `fslide`: `slide::slide`'s page loop over `fwords`, starting from
  `from_ok` instead of `update::updated`; ensures `slide::slid_pages`,
  exactly the slide's postcondition.
- `inplace::finish` under the crate feature `fused-slide`: `update_roots`
  then `fslide` (instead of `update_heap`, `update_roots`, `slide`); its
  postcondition (`ip_collected`, `kept_dense`) and so `icollect::collect_ip`
  and `ip_done` are unchanged. Host-only: staticlib `sandbox-gc-host`;
  `check.sh` verifies the host configurations with it and the others
  without. No new trusted text, no assume or external_body, no rlimit
  change.

### 8.2 Measurements [measured]

`logs/t4` (builds b1p = page-shift, the committed base, and b4 = b1p +
this code; 5 interleaved runs per workload; **load average 22-32** on 32
hardware threads during the runs, so the times are noisy; instructions
are not):

| workload | trace | placement | update + slide before -> after | compaction before -> after | x C++ compaction (after) |
|---|---:|---:|---|---|---:|
| large 8 | 19.8 | 28.1 | 61.0 -> 48.2 (-21 %) | 108.5 -> 96.2 (-11 %) | 1.19 |
| large 32 | 79.3 | 111.8 | 245.1 -> 193.3 (-21 %) | 436.2 -> 384.4 (-12 %) | 1.18 |
| large 128 | 317.2 | 444.0 | 988.6 -> 777.3 (-21 %) | 1750.0 -> 1538.7 (-12 %) | 1.19 |
| mixed 32 | 84.4 | 67.5 | 173.8 -> 145.6 (-16 %) | 325.8 -> 297.6 (-9 %) | 1.33 |
| mixed 128 | 358.7 | 268.8 | 715.4 -> 602.9 (-16 %) | 1342.9 -> 1230.5 (-8 %) | 1.39 |

(Million instructions per compaction, compaction every time, collections
at >= 90 % of the largest live size; the C++ compaction of section 2.1.)

**Abandon criterion** (6.3: under 10 % of update + slide): met with room,
-16 % to -21 % (the prototype b3 gave -15 % to -19 %).

The sweep policy's longest pause (Minstr) against the C++ longest:

| workload | base (m1) | page-shift (b1p) | + fused (b4) | C++ longest | ratio now |
|---|---:|---:|---:|---:|---:|
| large 8 | 117.2 | 115.6 | 101.6 | 36.4 | 2.79 |
| large 32 | 470.4 | 464.0 | 406.2 | 326.1 | 1.25 |
| large 128 | 1885.2 | 1859.4 | 1621.6 | 1296.8 | 1.25 |
| mixed 32 | 340-352 | 345.9 | 313.3 | 223.3 | 1.40 |
| mixed 128 | 1377-1433 | 1409.6 | 1276.7 | 887.4 | 1.44 |

Thread CPU per compaction, ms, median [minimum] of 5, same runs as the
C++ forced compaction (genc): finish (update + slide) 119.4 -> 96.5
[86.0 -> 60.3] at large 128, 31.8 -> 25.6 [31.0 -> 24.5] at large 32,
8.1 -> 6.5 at large 8, 94.4 -> 78.7 [48.3 -> 39.3] at mixed 128, 22.5 ->
18.7 [20.4 -> 18.2] at mixed 32 (-16..-30 %). The whole compaction
against the C++ compaction in the same runs (medians): 220 / 214 ms (1.03)
at large 128, 57.0 / 58.8 (0.97) at large 32, 14.5 / 15.2 (0.95) at large
8, 167 / 157 (1.06) at mixed 128, 40.8 / 45.0 (0.91) at mixed 32;
minimums 1.20 / 1.01 / 0.94 / 0.90 / 0.87. **In time the proved
compaction is now at the C++ compaction's level (0.9-1.2x); in
instructions it is 1.18-1.39x**, the remaining gap being the placement
(section 9). A quiet-machine measurement is still owed (6.1 step 3).

### 8.3 Checks

- `verified/gc/check.sh` (all sections: verus, verus32, audit, test,
  nopanic): passed; gc / gc-host / gc32 / gc32-host 690 verified each, 0
  errors (673 at the base, 676 after page-shift); cargo tests 32 + 32;
  no-panic sizes unchanged (in-place collector 5056 B riscv32imac, 4702 B
  thumbv7m: built without the feature).
- `verified/check.sh --only verus,verus32,verus-cargo,verus-gc,
  rlimit-margin,audit`: passed (`logs/checks-gate.log`); no function above
  50 % of its limit, the `fslide` functions not in the top 10 (the 10th is
  33.0 %); escape-hatch counts unchanged; `verified/THEOREMS.txt` lists no
  path that changed.
- Device staticlib (`gc-generational/cmpcode.sh` against 668b0345d,
  `logs/checks-cmpcode.log`): thumbv7m identical after normalization,
  xtensa identical with symbol names replaced, .text 107174 / 120845 bytes
  as before.
- Host sandbox ctests on a worktree build (`build/host`,
  `TOIT_SANDBOX_RUST_GC`, `_SWEEP`, prototypes; `fslide` linked,
  `update_heap` absent from the binary), with `TOIT_SANDBOX_GC_VERIFY=1`:
  `rust-inplace-all` 197/197 (`logs/ctest-inplace-verify.log`),
  `rust-sweep-all` with `TOIT_SANDBOX_GC_SWEEP_MIN_KB=0` 197/197
  (`logs/ctest-sweep-verify.log`). These also cover page-shift, which is in
  the same build.
- The measurement build with this code (b4) under heap verification:
  large 8 and mixed 8, compacting and sweeping modes: no finding.
- Seed/name stress (`gc-generational/bench_crate.sh`: widths 64/32, names
  lib/toit_gc/zzz, seeds 0-3; `logs/checks-bench.log`): 24 runs, no
  failure anywhere; `fslide::fslide` 12.5-23.7 %, `fslide::fslide_obj`
  12.8-15.1 %, `fslide::fused_word` 0.1 % of their limit; the crate's
  widest still `places::lemma_inner_step` 41.1 %.

### 8.4 What a device build with the fused pass would need

The fused pass is probably the right code for devices too (devices
compact at every collection, so their pause IS this compaction) and for
the minor collection (`collect_ip` on the young pages: on a host build
with the generational glue the feature applies to it automatically). It
is not enabled there. A device build needs:
1. the feature in the device feature set (`sandbox-gc` in
   `verified/vmverify/staticlib/Cargo.toml`, or a Kconfig option), which
   changes the device code on purpose (`cmpcode.sh` then reports the
   difference: it must be confined to `inplace::finish` and the new
   `fslide` functions);
2. code size: `check.sh nopanic` with the feature (riscv32imac and
   thumbv7m: `update_heap` and `slide` leave, `fslide` comes) and the
   classic-ESP32 firmware's IRAM/flash budget (the collector's placement
   in IRAM, if any);
3. a board measurement on the classic ESP32 (32-bit words, 4 kB pages,
   smaller objects): cycles of a compaction with and without the feature
   on the gcload workloads (the host's -16..-21 % of update + slide
   instructions need not carry over: the in-order Xtensa core gains from
   the saved loads and the saved second walk, but the fused loop has more
   live values for its registers);
4. nothing on the C++ side: the entry, its tables and its results are
   unchanged.

## 9. The placement: why 126 instructions per object, and is there a cheaper way? [measured, read]

What `places::places` computes, per marked object (`do_line`, `do_obj`):
1. find the next object start (`mark::next_marked` over the START bits:
   the proved marker sets one bit per marked object);
2. its size (`layout::obj_layout`: the header, its tag, for instances the
   class table, for arrays and strings their length word);
3. set the bits of its other words (`fill_bits`: the update, the slide and
   `dest_of` need every live word's bit);
4. its place: the cursor arithmetic of the next-fit rule over the BLOCK of
   objects that start in the same 32-word line (a block goes to the
   current page if it fits, else to the next page), and per line the line
   word (the block's destination minus the words of earlier objects'
   tails in the line, `strd`, a popcount for the line's first object).

Callgrind (section 2.2, 966 M for the run): next_marked 24 %, obj_layout
22 %, popcount 4 %, and the placement's own code 46 % (of which the
`fill_bits` mask and loop about 14 %, the rest the per-object cursor and
block bookkeeping, the per-line loop over every line of every page, and
the parameters `do_obj` passes by reference). Per object at large 128:
about 30 (walk) + 28 (size) + 18 (bits) + 50 (place, line word) = 126.

What the C++ gets for free: its MARKER sets the bit of every word of a
live object while it scans the object (it has just decoded the header to
find the reference slots, so the size costs it nothing more), and its
destination rule is per LINE: the destination of a line is the running
sum of the marked words before it (popcount of whole mark words, per line,
2.4 M for 3.5 M objects), an object's destination the line's plus the
marked words before it in the line. It never walks objects to place them.

Could the same `places` result come cheaper? The proposal "per-line live
counts from the bitmap by popcount, with a per-page prefix" needs the
ALL-WORDS bitmap, which exists only after step 3, i.e. after the
per-object size decode it was meant to avoid: with start bits a popcount
counts objects, not words. And the result `pmap` is defined over blocks
of objects STARTING in a line (`lsum` of their sizes, `places.rs` 1-37),
which an all-words bitmap cannot recover (adjacent objects' words are
indistinguishable), so even with full bits the next-fit rule needs the
starts. Hence:
- **no statement-preserving placement can avoid one size decode per
  object**: the sizes are not stored anywhere before the placement (the
  marker does not record them; the heap's headers are the only source);
- what remains reducible inside `places` is the bookkeeping (about 50 of
  the 126: fast paths for an object that does not cross a mark word, a
  check of the bit at the previous object's end before the general
  `next_marked`, fewer by-reference parameters), estimated at 20-30 % of
  the placement, about 100 M of 444 at large 128 (6 % of the compaction)
  [estimate]. Prototype b5 (`logs/t5`, unverified: test the bit at the
  previous object's end before `next_marked`; one masked OR when the
  object's other words lie in its start word): placement 444 -> 408 M
  (large 128), 111.8 -> 102.4 (large 32), 268.8 -> 245.9 (mixed 128):
  -8 %, the compaction -2 %. Not proved: not worth the cost now: `do_obj` and
  `do_line` carry the placement's largest invariants (`line_inv`,
  `head_ok`; `lemma_inner_step` and `do_obj` are among the crate's
  widest functions in the seed stress, 41 % and 35 %).

For the next stage's choice:
- **(d2)** removes the placement's walk entirely, but only by moving
  steps 2-3 into the marker (all-words bits set by `scan_obj`, which has
  the size already) AND by changing the placement rule to the C++'s
  per-line running sum (or keeping start bits in a second bitmap: caller
  storage, a trusted derivation clause). Both change `mark_base` (shared by
  the trace, weak maps, finalizers and the sweep) and replace `pmap`. Gain
  at most 444 -> about 30 M at large 128 (-27 % of today's compaction).
- **(a2)** skips the placement (and the slide) only for the unmoved
  prefix: 20-64 % of the sweep policy's compactions, nothing for
  compaction every time.
- **(c)** has no placement over the whole heap at all (only the evacuated
  objects get places), which is why its estimate is the lowest.
