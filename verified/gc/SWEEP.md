# A non-compacting full collection for the proved collector (design, stage 1)

## Status since 2026-12-26 (read first)

The commit of 2026-12-26 (ce4e03ced) replaced the sweep this document
describes (`sweepst::collect_sw`: one-word fillers, no reuse until
compaction) by `freelist::collect_sw_fl` (FreeListRegion headers and
reusable FreeRuns). Since gc/sweep-fl-proof, `freelist::collect_sw_fl` is proved to be a spec collection (section 10 below); what is proved, assumed and
UNPROVED for it is verified/gc/TRUSTED.md section 12 and
docs/sandbox-guarantee.md section 2.8 (U1 done; its glue: U4, U6, U7). For this document, per
section:

- Section 8 (stage S2, the marker): still true; the marker
  (`itrace`/`mark`) is shared by the compacting collection and the
  current sweep and did not change.
- Sections 3, 4 and 9.1: still verify; their `sweepst::lemma_sweep_objs`
  (now taking `sweep::tops_all`) and `swbridge::lemma_sw_spec` (section
  3.2) also prove the current sweep (section 10); no product path calls
  `collect_sw`.
- Sections 1, 2, 5, 6, 7 and 9.2 to 9.9 (measurements, design, plan, the
  trusted text, checks, the prototype's glue, tests, model-checker jobs
  and reviews):
  about removed code and jobs. **Section 6.1 (`sandbox_gc_sweep_verdicts`,
  clauses S1-S6) is not in force for any code**; the assumption of that
  name in verified/CONTRACTS.toml is a different text, for the new glue.

## 10. The free-list sweep's proof (branch `gc/sweep-fl-proof`)

On 2026-12-26 (commit ce4e03ced) the VM's sweeping entry
`entry::collect_sweep` switched from `sweepst::collect_sw` (this
document's sweep: one-word fillers) to `freelist::collect_sw_fl` (dead
gaps of three words or more get a 3-word `FreeListRegion` header, tag 9;
gaps of eight words or more are also recorded as reusable `FreeRun`s),
whose ensures were numeric bounds only. This section records what restored
the functional statement; section 6 is historical (see the status above);
the texts in force that name the sweep are verified/gc/TRUSTED.md
sections 10 and 12, verified/CONTRACTS.toml (`gc_equiv_trans` (2),
`sandbox_gc_sweep_verdicts`) and docs/sandbox-guarantee.md section 2.8.

- `collect_sw_fl` ensures `sweepst::sw_fl_done`: `sw_done_mbk` (section
  3.1) with `swept` replaced by `freelist::rswept` (every page tiled up to
  its new top by the survivors, one-word fillers and `FreeListRegion`s whose
  words hold no survivor's), plus `hf.loc == h.loc && hf.addr == h.addr`
  and the recorded runs `freelist::runs_swept` (each a dead gap of at least
  8 words of one page below its new top, holding a `FreeListRegion` of its
  length; the runs in (page, offset) order, so disjoint).
- The statement reads only what both sweeps share, `sweep::swept_top`
  (the new top, its sentinel, the survivors below it):
  `sweepst::lemma_sweep_objs` now takes `sweep::tops_all`, which
  `swept_all` and `rswept_all` both give. `swbridge::lemma_sw_spec`
  requires `sw_done || sw_fl_done` (section 3.2's argument unchanged: the
  bridge reads neither page predicate).
- `sweepst::lemma_sw_fl_old`: right after a free-list sweep the swept
  pages, taken as old pages, are `freelist::rtiled` and the runs satisfy
  `freelist::runs_free` (no old object in a run) and `runs_regions`, for a
  minor collection that promotes into them.
- A `FreeListRegion` is not an object of the model: like the one-word
  fillers, it is dead space below a page's top, described only by the
  page-word predicate; `layout::lay` gives tags other than 0..8 no valid
  layout, so no object of a model heap can carry tag 9 or 10.

## Historical: describes the collector before 2026-12-26; not in force

Branch `gc/full-nocompact-design` from `wip/collector-proofs` 9897dd143.
Copy: `opentoit-sandbox-artifacts/gc-sweep/README.md`. Measurements, scripts
and the measurement-only patch: `opentoit-sandbox-artifacts/gc-sweep/`.

**Stage S1 and the prototype gate: section 9** (side branch `gc/sweep-s1`
from `wip/collector-proofs` 9dae5dc6b; the assumption `sandbox_gc_sweep_verdicts` and the scope changes of section 6 are
in force since 2026-12-19 by independent review (section 6); hosts only; notes and logs:
`opentoit-sandbox-artifacts/gc-sweep/s1.md`, `gc-sweep/s1/`).

Confidence tags: **[measured]** this stage, on the host (scripts named);
**[proved]** checked by Verus at 64 and 32 bits in this branch; **[read]**
read in the code; **[estimate]** mine, with its assumptions.

## 0. Short version

- **Where the proved full collection's time goes** (section 1, host, 5 runs,
  medians, one idle core): at 105.6 MB live it takes 247 ms: mark 123 ms
  (50 %), placement 25 ms (10 %), heap update 48 ms (20 %), slide 51 ms (20 %).
  The C++ old-space collection on the same heap: mark 50 ms, destinations
  2.5 ms, sweep 4.0 ms (57 ms), or compaction 54 ms (109 ms).
- **The proved MARKER alone is slower than the whole C++ mark-sweep at 32
  and 128 MB** (27 vs 14.5 ms, 123 vs 57 ms), and at 128 MB slower than
  the C++ compacting collection (109 ms). At 8 MB it is on par (3.7 vs 3.3
  ms). Two causes, both measured or read: the 64-entry mark stack
  overflows and the whole live heap is re-walked (2 rescans at 128 MB;
  with a 4096-entry stack: no rescans, mark 78.5 ms, a third less), and a
  binary search over the page table for every reference the marker
  follows (12 probes at 4228 pages; the C++ computes the metadata address).
  **So the design must address marking too** (section 5, stage S2).
- **Design** (section 2): after the in-place trace, SWEEP instead of
  place/update/slide: every page keeps its marked objects in place, the
  words between them become one-word fillers, the word after the last one
  the zero sentinel (the page's new top), and pages without a marked object
  are freed. **Free space is not allocated into** until a compaction (the
  task's option (a)); allocation continues in fresh pages as today. The
  measured cost of (a) is small on the large heaps: dead words in partly
  live pages are 0.9-4.8 % of their words, and only 3-70 % of those lie in
  runs of 32 words or more, so a free-run allocator (option (b)) would win
  back at most 3 % of the heap at 128 MB. On a small-device heap (4 kB
  pages, 10-100 KB) partly live pages are 48-61 % dead: **compaction every
  time stays the policy there.** [Superseded by later stages for the
  combined modes: there `TOIT_SANDBOX_GC_SWEEP_MIN_KB` defaults to 0, so
  small heaps sweep too (GENSWEEP.md 8; `rust_sweep_min_bytes`); the
  sweep and evacuation modes alone keep 1024 KB.]
- **Compaction** is the existing `icollect::collect_ip`, unchanged,
  triggered when the waste a sweep leaves (sum of new tops minus live
  words) exceeds a threshold, on try-hard, and always below a heap size
  (section 2.3).
- **The statement** (section 3, **[proved]**): a sweep keeps every marked
  object at its address, so its result is the in-place collector's state
  for the identity placement with every page kept. It satisfies
  `ip_collected` and `fin_done` unchanged: exactly the hypotheses of
  `bridge::lemma_spec_collection_core_ip_w`. **No new bridge, no spec
  change**; the spec's `collection` renumbers ids (the bridge already does
  that for compaction) and needs a live set that holds the roots and is
  closed, which the marked set is.
- **Proved in this stage** (section 4): the sweep of a page and of every
  page, the tiling of the swept pages for the next minor collection
  (`lemma_swept_otiled`), and the whole executable sweeping collection
  `sweepst::collect_sw` (check, trace, sweep) with its statement `sw_done`.
  **653 verified items at 64 and at 32 bits (636 + 17)**, two new modules,
  no assume, no external_body, no trusted item, no rlimit change. Not
  linked: device code unchanged.
- **New trusted text**: none for the collector (the existing derivation
  point `entry::derive` serves a sweep entry). One assumption (in force since 2026-12-19) for
  the C++ side of the entry: what the glue does with a sweep's results
  (`sandbox_gc_sweep_verdicts`, section 6.1), with scope changes of approved
  texts (6.2).
- **Stage S2 done for hosts** (section 8, branch gc/marker-speed): a
  1024-entry mark stack (no rescans) and an O(1) page guess checked against
  the page table, as crate features set by host builds only: the proved
  compacting collection went from 11.8 / 63.5 / 281 ms to 9.8 / 38.6 / 153
  ms at 6.6 / 26.4 / 105.6 MB live (-17 / -39 / -45 %); the marker from 4.1
  / 29.7 / 135 ms to 3.7 / 14.3 / 56 ms, on par with the C++ marker. No
  statement changed, nothing new trusted, the device code identical.
- **Expected pauses** (section 5.2, **[estimate]**, written before S2): 105.6 MB live, sweep
  with today's marker 135-150 ms (today 247 ms, C++ 57 ms sweep / 109 ms
  compact); with a large mark stack 90-105 ms; with an O(1) page lookup as
  well 65-80 ms, about 1.2-1.4x the C++ mark-sweep.

*Correction (2026-12-15, TIME.md, branch gc/time-study):* the C++
"old-space collection" these comparisons use is, at the workloads' full
live size, a COMPACTION (the C++ collector mark-sweeps only while the heap
grows: at most 6.6 / 15.9 / 63.7 MB live on large 8 / 32 / 128, 15.8 MB on
mixed). Section 9.7's "a sweeping collection costs 0.40-0.52x a C++
old-space collection" and "the typical full collection is a sweep at
0.4-0.5x the C++ old-space collection's work" therefore set the sweep
beside the C++ compaction. Against a C++ mark-sweep of the same heap
(forced, `TOIT_GC_FORCE=s`) the proved sweep costs 0.85-0.93x its
instructions and 0.6-1.2x its cycles (mixed 0.6x, large 0.8-1.2x; hog
2.1x): about even, not half. The C++ collector's typical collection is a
scavenge (66-87 % of its GC cycles). TIME.md sections 2-3.


## 1. Measurements

Host build `build/host-rgc` (TOIT_SANDBOX_RUST_GC=ON, Release) with the
measurement-only patch `gc-sweep/scripts/measure-phases.patch` (never
committed): timers between the phases of `collect_ip` (an `extern "C"`
tick the glue implements with `clock_gettime`), one line per collection
(`RPH`); timers in `TwoSpaceHeap::perform_garbage_collection` (`CPH`), and
knobs `TOIT_GC_FORCE_SWEEP`/`TOIT_GC_FORCE_COMPACT` for the C++ decision.
Workloads: `gc-tail-nursery/progs/trusted-load.toit` (`large MB ROUNDS`: a
live set of 16-element arrays of strings, 1 MB of garbage per round, 1/64
of the live set replaced per round; `mixed`), the stage-F method: the
proved collector for every process (`TOIT_SANDBOX_GC=rust-inplace-all`, no
minor collections: every collection is a full one) against the C++
generational collector. Pinned to one CPU whose hyperthread sibling was
idle (14 and 12), 5 runs each, per run the median over the collections at
>= 90 % of the run's largest live size, then the median over the runs
(`scripts/phases.sh`, `scripts/phases.awk`; logs `logs/phases-*.txt`).

### 1.1 Phase times, ms (live in MB)

Proved full collection (`collect_ip`), 64-entry mark stack (as linked):

| workload | live | mark | places | update heap | slide | total | ms/MB |
|---|---:|---:|---:|---:|---:|---:|---:|
| large 8 30 | 6.6 | 3.72 | 1.55 | 2.38 | 2.49 | 10.15 | 1.54 |
| large 32 30 | 26.4 | 27.30 | 6.28 | 10.70 | 11.09 | 55.42 | 2.10 |
| mixed 32 40 | 19.4 | 23.58 | 3.77 | 7.08 | 6.48 | 40.95 | 2.12 |
| large 128 20 | 105.6 | 122.81 | 25.09 | 48.27 | 50.51 | 246.84 | 2.34 |
| mixed 128 40 | 77.3 | 117.14 | 14.64 | 33.13 | 28.34 | 193.37 | 2.50 |

(Clearing the bitmap 0.0-0.2 ms, the weak/finalizer passes, the root
update and the node update below 0.01 ms each: omitted.) Mark-stack
rescans: 1 at 8 MB (most collections), 1-2 at 32 MB, 2 at 128 MB.

Measurement-only build with a 4096-entry mark stack (`logs/ms4096-*.txt`;
no rescans anywhere):

| workload | live | mark | places | update heap | slide | total |
|---|---:|---:|---:|---:|---:|---:|
| large 8 30 | 6.6 | 3.41 | 1.62 | 2.38 | 2.48 | 9.90 |
| large 32 30 | 26.4 | 17.03 | 6.61 | 10.84 | 11.29 | 45.81 |
| mixed 32 40 | 19.4 | 12.47 | 3.91 | 7.11 | 6.44 | 29.97 |
| large 128 20 | 105.6 | 78.51 | 25.95 | 49.27 | 51.07 | 205.00 |
| mixed 128 40 | 77.3 | 55.25 | 14.96 | 34.80 | 28.63 | 133.77 |

C++ old-space collection on the same workloads (mark = roots, stack,
finalizer passes; dest = `compute_compaction_destinations`, done on every
old-space collection; finish = sweep or compaction):

| workload | live | mode | mark | dest | finish | total | ms/MB |
|---|---:|---|---:|---:|---:|---:|---:|
| large 8 30 | 6.6 | forced sweep | 3.47 | 0.16 | 0.27 | 3.90 | 0.59 |
| large 8 30 | 6.6 | forced compaction | 3.32 | 0.16 | 3.35 | 6.83 | 1.04 |
| large 32 30 | 26.4 | forced sweep | 12.97 | 0.61 | 0.94 | 14.51 | 0.55 |
| large 32 30 | 26.4 | forced compaction | 12.98 | 0.64 | 13.25 | 26.87 | 1.02 |
| mixed 32 40 | 19.3 | forced sweep | 9.77 | 0.70 | 1.63 | 12.10 | 0.63 |
| mixed 32 40 | 19.3 | forced compaction | 9.26 | 0.53 | 9.56 | 19.34 | 1.00 |
| large 128 20 | 105.5 | forced sweep | 50.07 | 2.49 | 4.02 | 56.59 | 0.54 |
| large 128 20 | 105.5 | forced compaction | 52.36 | 2.54 | 54.13 | 109.03 | 1.03 |
| mixed 128 40 | 77.2 | forced sweep | 36.06 | 2.44 | 5.44 | 43.94 | 0.57 |
| mixed 128 40 | 77.2 | forced compaction | 36.01 | 2.35 | 36.20 | 74.56 | 0.97 |

Unforced, the C++ collector chose compaction in 22 % of its old-space
collections on these workloads (65 of 295, all sizes, 5 runs each).

### 1.2 The target

- C++ mark-sweep: 0.54-0.63 ms per MB live; the proved full collection
  1.54-2.50 ms/MB: 2.6-4.4x. (Stage F measured 2.6-4.6 ms/MB on a loaded
  machine; the ratio is the same.)
- Mark + sweep with the proved marker as it is: the marker alone is 0.56
  (8 MB), 1.03 (32 MB) and 1.16-1.52 (128 MB) ms/MB: from 32 MB on it
  exceeds the whole C++ mark-sweep, and at 128 MB the C++ compacting
  collection. **Marking needs work as well**, not only compaction.
- The marker's per-MB cost grows with the heap (0.52 to 0.74 ms/MB without
  rescans, 8 to 128 MB) while the C++ marker's does not (0.50 to 0.47):
  consistent with the page-table binary search (`space::find_page`, called
  by `mark::mark_val` and `mark::scan_obj` for every reference: log2(nf)
  dependent loads, 8 at 265 pages, 12 at 4228) **[read; the attribution is
  an inference, not separately measured]**.
- The sweep itself costs the C++ 0.04-0.07 ms/MB (it reads mark words
  only: its marker sets the bit of every word of a live object). The
  proved marker sets start bits only, so a proved sweep reads each live
  object's header for its size, like the placement does (0.15-0.25 ms/MB);
  expected sweep cost 0.5-1x the placement **[estimate]**.

### 1.3 Fragmentation after marking (what option (a) wastes)

From the bitmap after placement (every word of every live object marked),
per 32 kB page and per 4 kB window (`scripts/frag.sh`, `scripts/frag.awk`,
`logs/frag.txt`; one run, the collections at >= 90 % of the largest live
size, medians; "dead" = unmarked words in pages that have a live word, as
a share of those pages' words; "r32" = share of those dead words lying in
zero runs of at least 32 words):

| workload | live MB | pages | empty pages | dead | r32 | empty 4 kB | dead 4 kB | r32 4 kB |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| large 8 30 | 6.6 | 265 | 18.9 % | 1.7 % | 70 % | 19.7 % | 0.7 % | 20 % |
| large 32 30 | 26.4 | 1057 | 18.0 % | 2.6 % | 19 % | 18.3 % | 2.2 % | 4 % |
| mixed 32 40 | 19.4 | 777 | 19.3 % | 1.2 % | 53 % | 19.7 % | 0.7 % | 23 % |
| large 128 20 | 105.6 | 4228 | 16.1 % | 4.8 % | 3 % | 16.2 % | 4.6 % | 1 % |
| mixed 128 40 | 77.3 | 3096 | 19.5 % | 0.9 % | 33 % | 19.6 % | 0.6 % | 15 % |
| worker 20 | 1.1 | 36 | 0 % | 5.2 % | 77 % | 1.0 % | 4.2 % | 71 % |
| hog 3 | 139 | 4533 | 0 % | 2.8 % | 100 % | 0 % | 2.8 % | 100 % |
| json 20 | 0.01 | 1 | 0 % | 79 % | 99 % | 50 % | 59 % | 96 % |
| richards 20 | 0.01 | 1 | 0 % | 79 % | 99 % | 50 % | 59 % | 96 % |
| deltablue 20 | 0.02 | 2 | 0 % | 61 % | 80 % | 25 % | 48 % | 66 % |
| strings 20 | 0.01 | 2 | 0 % | 90 % | 100 % | 75 % | 61 % | 100 % |
| maps 20 | 0.02 | 2 | 0 % | 73 % | 89 % | 31 % | 61 % | 80 % |

Reading: on the large heaps the garbage of a collection is mostly whole
pages (16-20 % of the pages are empty: what the sweep frees) and the
partly live pages are dense (1-5 % dead, mostly in holes shorter than 32
words, which no run allocator would use). Caveat: these heaps were
compacted at every earlier collection; under repeated sweeps the holes in
old pages accumulate (the "replace 1/64 per round" pattern punches holes
into old pages at every round), which only a prototype can measure
(section 5.3). The small heaps (the gcload workloads, host objects; on a
device the objects are 32-bit and the pages 4 kB, so the 4 kB column is
the closer one) are the opposite: half of the words of a partly live 4 kB
page are dead after a collection; a sweep without reuse would keep 1-1.5x
the live data as waste. **Small heaps keep compacting at every
collection**: the waste would cost more collections, and a whole
collection of a 100 kB heap is already short (gc-device: milliseconds on
the classic ESP32).

## 2. Design

### 2.1 What a sweeping full collection does

1. The page-table check (`space::check_ftab`) and the in-place trace
   (`itrace::trace_ip`, unchanged: weak maps hidden, roots marked, the weak
   pass, the finalizer pass, the VM nodes; mark bits = start words of the
   marked objects).
2. The sweep (`sweep::sweep_pages`): per page in table order, walk the
   start bits (`mark::next_marked`); before each marked object, the words
   since the previous one's end become one-word fillers
   (`FreeListRegion::single_free_word_header()`, the crate's
   `tail::filler_word`); the end of the last marked object is the page's
   new top, where the zero sentinel goes; the new top goes into the
   `tused` table. A page whose new top is 0 has no live object.
3. Nothing else: roots, node slots and live objects keep their words (no
   address changed); the verdicts are the trace's.
4. The glue keeps the pages with a non-zero top in table order (a sentinel
   at each top, as now), frees the others (or keeps one as the spare page),
   clears the mark bits, and continues allocating in the spare page or a
   fresh page.

No stack is shrunk in a sweep (as in the C++ mark-sweep): `Ctx::smin` is
`usize::MAX` for it; compactions keep shrinking stacks.

### 2.2 Free-space representation: one-word fillers, no reuse until compaction

Decided: **(a), with one-word fillers, and page tails not reused while
generations are on.**

- Why not reuse holes (b): the measurements (1.3) show 1-5 % dead words in
  partly live pages on the large heaps, most of them in holes below 32
  words; a first-fit over runs of >= 32 words would recover 0.1-1.6 % of
  the heap. It would need a second allocation path (a run table, a bump
  region per run, the run's remainder closed with a filler on switching),
  in the glue's slow path (`copying_allocate_slow`) or in the core, and
  with generations it is wrong in principle: the tail nursery's young
  generation is "the pages after the old/young boundary"; allocating into
  holes of old pages would put young objects among old ones, which the
  minor collection (young = tail pages, `gen::mheap_ok`) excludes. The C++
  avoids this by promoting into free lists, which the tail nursery
  deliberately does not do.
- Why one-word fillers and not free-list regions (header, byte size, next):
  the crate's tiling vocabulary (`tail::tiled`, `gscan::otiled`, the card
  scan `gscan::scan_page`, `tiling.rs`) knows objects and one-word fillers
  only; the C++ heap walkers (`do_objects`: debug histogram, heap print,
  v2 validation) accept both. One-word fillers cost one store per dead
  word in a kept page: 1-5 % of the heap on the measured heaps (at 128 MB
  about 5 MB of stores, well under 1 ms). A region header (C++
  `FreeListRegion::create_at`: header word `(-1 << 5 | 9) << 1`, size in
  bytes, next = null) for runs of >= 3 words is an optimization for later
  (stage S5), with new tiling predicates and a card-scan step over regions;
  worth it only if a prototype shows heaps with large dead runs in kept
  pages.
- Page tails: after a sweep every kept page has free words after its top.
  Without generations the glue may reopen the largest tails as bump
  regions (the existing "tail reopening" of the last page after a
  compaction, generalized); allocation at a page's top keeps the tiling.
  [Superseded by later stages: the code reopens only the tail of the
  page before the spare page (`rust_gc_reuse_tail`, host knob
  `TOIT_SANDBOX_GC_REUSE_TAIL=1`, Kconfig
  TOIT_SANDBOX_RUST_GC_REUSE_TAIL), off by default.]
  With generations on: not reused (young must stay in tail pages).

### 2.3 Compaction trigger

Compaction = `icollect::collect_ip`, unchanged. Policy (glue, C++, like
today's full/minor policy):

- always compact when the heap is below `TOIT_SANDBOX_GC_SWEEP_MIN_KB`
  (default 1024 kB; on devices: always, section 1.3);
- compact on try-hard (the allocation failed after a collection) and when
  the heap is at its limit or floor (a sweep frees whole pages only);
- otherwise sweep, and record the waste the sweep left: `W = sum(new tops)
  - live words` (the sweep returns live words per page, stage S1);
  compact at the next full collection if `W >= max(1 page, F x kept
  pages)`, F = 1/8 by default (the C++ compacts when compaction would free
  at least one more chunk than sweeping; F trades pause against memory).

The decision is taken before the collection, from the previous sweep's
waste: a combined entry that decides after marking (as the C++ does) would
need a mid-collection branch between two proved continuations, possible
(`trace_ip` is a separate function with a separate postcondition) but not
needed for a first version.

### 2.4 Interaction with the generational design

- Tiling: the next minor collection needs its old pages tiled by objects
  and one-word fillers (`gscan::otiled`). **[proved]**
  `sweep::lemma_swept_otiled`: the swept pages, with the marked objects at
  their places and the new tops as used words, are `otiled`, `obounds`,
  `oapart` (the same conclusion as `tiling::lemma_kept_otiled` for a
  compaction). The lemma in words: below the new top each word belongs to a
  marked object or is a filler (`sweep::swept`), so after each object and
  after each filler outside objects comes an object start, a filler or the
  top.
- Cards: after a full collection the nursery is empty and every card can be
  cleared, as after a compacting one; the boundary moves to the end of the
  kept pages; the kept pages are old.
- Weak maps and finalizers: the trace is reused unchanged. `itrace::traced`
  (the postcondition of `trace_ip`) is today already a separate proved
  statement: `collect_ip`'s first half; nothing had to be factored out.
  `traced` gives what the sweep and its statement need: `heap_ok` of the
  traced heap, `mark_base` (bits = marked starts, marked set closed),
  `from_ok`, `roots_in`, the reachable-implies-marked facts, the nodes'
  `inode_out`. The node fates of the compaction (`fin_done`) follow for the
  sweep from `inode_out` because the address map is the identity
  (`icollect::lemma_fate_ip` with the identity placement).
- A FREE verdict's key is overwritten by fillers (sweep) just as by the
  slide (compaction): the glue reads the external address and size before
  the call already.

### 2.5 Heap quota and the C++ glue

What changes for the glue (`SandboxRustCollector::collect`) after a sweep:

- the kept pages are the pages with a non-zero top, in table order (not a
  prefix of the table as after `collect_ip`): freed pages may be anywhere
  in the list; `Space::size` is the kept pages (plus the spare), at least 1
  and at most nf: the property the heap-quota jobs assume is unchanged;
- the used bytes are the live bytes (sum of live words the sweep returns,
  not the sum of the tops: the fillers are free but not reusable);
  `copying_closed_used_` is the sum of the kept pages' tops (what is
  closed for allocation);
- the allocation page: the spare page if a page was freed, else a new page
  (`copying_allocate_slow`), never a partly live page while generations are
  on;
- the verify mode (`verify_and_poison`) must not poison below the tops: it
  walks each kept page from 0 to its top (objects and fillers) instead of
  assuming density.

Model-checker jobs: `gc-rebuild`, `gc-rebuild-two`, `gc-rebuild-empty`
(harness `verified/cxx/harness/gc_rebuild.cc`) get a sweep mode: any tops
per page including 0 in the middle of the list; the kept list is the
non-zero pages in order; accounting as above; no pointer into a freed page
(a freed page has no live object: proved, `swept` with top 0). The
`heap-quota-*` jobs need no change if `Space::size` keeps its meaning.

## 3. The abstract statement

### 3.1 Signatures (`verified/gc/src/sweep.rs`, `sweepst.rs`)

```rust
// sweep.rs
pub open spec fn pobj(h: H, mk: Mk, p: int, j: int) -> bool;   // marked, from-space, on page p
pub open spec fn mcov(h: H, mk: Mk, p: int, q: int) -> bool;   // word q of page p is a marked object's
pub open spec fn swq(h: H, mk: Mk, fp: Map<(int, int), PointsTo<usize>>, p: int, q: int) -> bool
    { mcov(h, mk, p, q) || filler(fp, p, q) }
pub open spec fn swept(c: Ctx, h: H, mk: Mk, fp: Map<(int, int), PointsTo<usize>>, p: int, e: int) -> bool {
    &&& 0 <= e <= c.pw - 1
    &&& fp[(p, e)].is_init() && fp[(p, e)].value() == 0
    &&& forall|j: int| #[trigger] pobj(h, mk, p, j) ==> foff(h, j) + size(h, j) <= e
    &&& forall|q: int| 0 <= q < e ==> #[trigger] swq(h, mk, fp, p, q)
}
pub open spec fn swept_all(c, h, mk, fp0, fp, tused, tup) -> bool;
    // fshape; words outside the pages and words of marked objects unchanged;
    // every page swept with its new top in tused
pub fn sweep_page(c: &Ctx, m: &MCtx, pi: usize, Ghost(h), Ghost(mk), Tracked(ro), Tracked(mtp),
                  Tracked(mb), Tracked(fp)) -> (e: usize)
    requires ctx_ok, fpages_ok, ftab_ok, ctab_ok, heap_ok(c, h), mctx_ok, mtab_ok,
             bits_ok(c, m, h, mk), *mb == mk.mb, fshape(c, old(fp)), pwords(h, mk, old(fp), pi), pi < c.nf,
    ensures  pframe(c, h, mk, old(fp), final(fp), pi), swept(c, h, mk, final(fp), pi, e);
pub fn sweep_pages(c, m, tused, Ghost(h), Ghost(mk), Tracked(ro), Tracked(mtp), Tracked(mb), Tracked(fp), Tracked(tup))
    requires ..., bits_ok(c, m, h, mk), from_ok(c, h, old(fp)), the tused permissions,
    ensures  swept_all(c, h, mk, old(fp), final(fp), tused, final(tup));
pub proof fn lemma_swept_otiled(c, h, mk, fp, oc: OCtx, h2, ol, op)
    requires heap_ok(c, h), oc.no == c.nf, every page swept with top oend(oc, p),
             ol = the marked objects at h.loc, sizes of h2 = sizes of h, op = fp below the tops,
    ensures  otiled(c, oc, h2, ol, op), obounds(oc, h2, ol), oapart(h2, ol);

// sweepst.rs
pub open spec fn ploc(h: H, mk: Mk) -> Map<int, (int, int)> { h.loc }        // identity placement
pub open spec fn sw_st(c, h, mk, fp, rp, tup) -> St { ip_st(c, h, mk, ploc(h, mk), fp, rp, tup, c.nf as int) }
pub proof fn lemma_ploc(c, h, mk) ensures place_ok(c, h, mk, ploc(h, mk)), naddr(c, h, mk, ploc(h, mk)) == h.addr;
pub proof fn lemma_sweep_objs(...)        // traced facts + swept_all
    ensures ip_collected(c, h, sw_st(c, h, mk, fp, rp, tup), rptr, rv, rvp, tused, c.nf as int);
pub open spec fn sw_done(c, h, st, rptr, rv, nodes, nm, ncb, nn, tused, mk, lw) -> bool {   // lw: stage S1
    exists|hs, nodes2, hw, nodesw, hf, main|
        hide_ok(c, h, hs, nodes, nodes2, ncb) && weak_ok(c, hs, hw, nodes2, nodesw, ncb)
        && heap_ok(c, hs) && heap_ok(c, hw) && heap_ok(c, hf)
        && ip_collected(c, hf, st, rptr, rv, fin_roots(rv, nodesw), tused, c.nf as int)
        && fin_done(c, hw, hf, st, rv, nodesw, nm, ncb, nn, main)
        && (the nodes' keys, lambdas, kinds as given)
        && forall|p| 0 <= p < c.nf ==> swept(c, hf, mk, st.tp, p, st.tus[p])
        && lw == swlive::tlive(hf, mk, c.pw, c.nf)                     // stage S1
}
pub fn collect_sw(c, m, rptr, rlen, nptr, ncb, nn, tused, Ghost(h), Ghost(rv), Ghost(nodes),
                  Tracked(st), Tracked(ro), Tracked(mtp), Tracked(mb), Tracked(nm), Tracked(tup)) -> Option<(usize, Tracked<Mk>)>
    requires collect_ip's preconditions without the line words, and c.smin == usize::MAX,
    ensures  Some((lw, mk)) => sw_done(c, h, sw_st(c, h, mk, st.fp, st.rp, tup), rptr, rv, nodes, nm, ncb, nn, tused, mk, lw)
                 && lw <= stops(tup, nf) <= nf * (pw - 1) && lw < nf * pw < usize::MAX,     // stage S1
             None => nothing changed;
```

### 3.2 Relation to the spec's `collection` / `gc_steps`

`sw_done` is `icollect::ip_done` with `tn = nf` and one conjunct replaced
(`tiling::kept_dense` by `swept`). The bridge theorem
`bridge::lemma_spec_collection_core_ip_w` takes from `ip_done` exactly
`hide_ok`, `weak_ok`, the three `heap_ok`, `ip_collected`, `fin_done` and
the node equalities, never `kept_dense` [read: its requires, bridge.rs
1516-1539]. So a sweeping collection is a spec `collection` and a
`gc_steps` step with no new bridge proof and no spec change: choose the
witnesses of `sw_done` and apply the theorem.

What the check of the spec's `collection` found: it renumbers ids
(`gcbridge::ren_of(live_seq(...))`), and the bridge already does this for
the compacting collector; the spec does not require dead objects' ids to be
kept, nor dropped: `ren_ok` asks for a live set that holds the roots and is
closed under references ("it may hold more", verified/spec/src/v2/gc.rs
31-36), as the minor-collection bridge found. For the sweep the live set
is the marked set (exactly what the finalizer roots reach), as for the
compaction; the renaming's address map `a2[k] = st.addr2[back[k]]` is the
old address of each survivor: the identity on addresses. The bridge got no
simpler because nothing in it had to change.

## 4. What is proved (this branch)

| commit | items | what |
|---|---:|---|
| e9043363a | +13 | `sweep.rs`: `fill_run`, `lemma_bit_obj`, `sweep_page`, `lemma_swept_frame`, `sweep_pages`, `lemma_swept_otiled` (and specs) |
| 2c88ee5b9 | +4 | `sweepst.rs`: `lemma_ploc`, `lemma_no_shrink`, `lemma_sweep_objs` (spinoff prover), `collect_sw` |

- Verus: 653 verified, 0 errors at 64 and at 32 bits (636 before);
  `verified/gc/check.sh` all sections pass (escape hatches 3 entries as
  before, 32 tests per width, no-panic sizes unchanged: riscv32imac
  in-place collector 5056 bytes, thumbv7m 4702). The gate sections and the
  device-code comparison: section 7.
- Not proved in stage S0: the sweep's live-word count (an executable sum
  with a bound, its meaning as the sizes' sum), an entry
  (`toit_gc_collect_sweep` or a mode of `collect_inplace`), no-panic and
  size of the sweep code on the device targets. **All three are done in
  stage S1 (section 9.1).**

Why this is the right foundation: the sweep page walk is the only new
executable step of a sweeping collection; with `collect_sw` the whole
proved collection exists end to end, so what remains is glue, policy and
performance work, which a prototype can measure with the proved code
itself (section 5.3).

## 5. Staged plan

### 5.1 Stages

| stage | what | proof | glue / MC | estimate | risk |
|---|---|---|---|---|---|
| S0 (done) | sweep, statement, tiling, `collect_sw` | 17 items | - | - | - |
| S1 | entry: `collect_inplace` gets a mode (sweep: `Ctx { smin: usize::MAX, ..d.c }`, `collect_sw`; the same `entry::derive`); live words per page returned; no-panic check and device size for the sweep path | small (live-word sum through `places::lsum` lemmas; entry glue: the `entry_ok` clauses do not mention `smin`) | glue: page list from non-zero tops, accounting, spare page, verify mode; `gc-rebuild*` sweep mode | 2-4 agent-days | low |
| S2 (done for hosts, section 8: compile-time features instead of caller-supplied storage) | marking: a caller-supplied mark stack (length a power of two, checked; 64 entries on devices, 4096+ on hosts) instead of the fixed 64-entry array; O(1) page lookup for `mark_val`/`scan_obj` (a glue table indexed by `(addr - base) >> page_shift`, its entries checked against `ftab` at use, the binary search as fallback): no new trust | re-proof of `mark.rs` pieces (`stack_ok` over a slice, `lemma_mask` for the length, `locate` with the table); the marker's statement unchanged | glue: the two tables (E3-like permissions); device: stack stays 64 | 1-2 agent-weeks | medium: `mark.rs` proofs near their limits (`hide` used already); rlimit margin |
| S3 | policy: sweep above `SWEEP_MIN_KB`, compaction trigger by waste, try-hard; generational glue: after a sweeping full collection the kept pages are old | none | policy + MC jobs of the generational glue (`gen-glue*`) | 3-5 days | the waste accumulation under repeated sweeps (prototype gate) |
| S4 | the single-pass compaction (update and slide in one walk, as the C++ `CompactingVisitor`; the line words give every destination) | new: the slide's frame with references updated on the fly; the statement unchanged | none | 2-3 weeks | high; only if compaction pauses matter after S3 (it runs every 5-10th full collection) |
| S5 | free-list regions for long dead runs (and their reuse without generations) | new tiling predicates, card scan steps over regions | allocator in the glue slow path | 2-3 weeks | only if a prototype shows long runs in kept pages |

The allocator: none in S1-S3 (option (a)): the bump-pointer fast path in
the core and `copying_allocate_slow` are unchanged. If S5 ever comes, a
free-run allocator lives in the glue's slow path (`copying_allocate_slow`
picks the next run of at least the request's size from a run table the
sweep returns, sets `top`/`limit` to it and closes the previous run's
remainder with a filler); its contract: the region handed to the bump
pointer is free (no live object), inside one page, and tiling is kept by
closing the remainder; it is C++ glue and would be model-checked like the
page rebuild, not proved in Rust (the fast path stays in the core with
its existing contract).

### 5.2 Expected pauses ([estimate])

Assumptions: mark as measured (64 or 4096 entries); sweep = 0.5-1.0x the
measured placement time plus fillers over the dead words of kept pages at
10 GB/s; the glue's apply step as today (0.16 ms at 8 MB, scales with
pages); the O(1) page lookup brings the marker to 0.5-0.55 ms/MB (the C++
marker's 0.47-0.50 plus 10 %), unmeasured.

| live | today (proved compact) | sweep, 64-entry stack | sweep, 4096 stack | + O(1) lookup | C++ mark-sweep | C++ compact |
|---:|---:|---:|---:|---:|---:|---:|
| 6.6 MB (8 MB heap) | 10.2 ms | 4.5-5.3 ms | 4.2-5.0 ms | 4.1-5.2 ms | 3.9 ms | 6.8 ms |
| 26.4 MB (32 MB) | 55.4 ms | 30-34 ms | 20-24 ms | 16-20 ms | 14.5 ms | 26.9 ms |
| 105.6 MB (128 MB) | 247 ms | 135-150 ms | 91-105 ms | 65-80 ms | 56.6 ms | 109 ms |

Throughput: with every collection full (rust-inplace-all), GC time falls
by the same factor (the sweep replaces 50 % of today's collection time
with roughly 5-10 %); with minor collections (stage-F glue) full
collections are 17-19 per run and dominate the longest pause, not the
total. Compactions still happen (by the trigger) and then cost today's
`collect_ip` time; with F = 1/8 and 1-5 % waste per sweep, about every
3rd to 12th full collection [estimate, to be measured].

### 5.3 What a prototype must show before S2-S5 are committed to

`collect_sw` is proved already, so the prototype is the glue (C++ only,
host, behind a test knob `TOIT_SANDBOX_GC_SWEEP=1`) calling it through a
temporary entry; it must show, on the stage-F workloads and the device-like
small heaps:

1. the sweep's real cost (expected 0.5-1x the placement) and the pause
   reduction (expected 0.55-0.6x today's full collection with the 64-entry
   stack);
2. the waste accumulation under repeated sweeps with the trigger (how often
   compaction runs; peak pages against today) and that the heap-quota
   behaviour (OOM points of the sandbox tests) does not get worse;
3. that the minor collection's card scan over swept old pages works
   (the stage-F glue with sweeping full collections; the verify mode);
4. separately, the marker's gain from a 4096-entry stack (measured here:
   a third at 128 MB) and from a direct page lookup (prototype the table in
   an unverified copy first, as here with the stack).

Abandon criteria: if the sweep plus trigger keeps the longest pause above
1.5x the C++ old-space pause at 32 and 128 MB even with S2's marker, the
remaining gap is the marker's memory behaviour, not the policy.

## 6. Trusted text

No new trusted function: the sweep entry reuses `entry::derive` (its
`entry_ok` contains every precondition of `collect_sw`, and `smin` appears
in none of its clauses; the entry passes `smin = usize::MAX` itself;
*proved*: Verus checks the call). What the C++ does with a sweep's
results is a **separate assumption `sandbox_gc_sweep_verdicts`**
(6.1), not an amendment of the approved `sandbox_gc_verdicts`, which keeps
governing every compacting collection, including those of a heap in a
sweep mode. Approved texts that name only the compacting entry need scope
changes, listed with their old and new wording in 6.2.

**In force since 2026-12-19 by independent review** (the owner's decision
of 2026-12-19: trusted texts go into force after an independent critical
review instead of his approval; reports under `opentoit-sandbox-artifacts/`:
`trusted-review-sweep/` (findings F1-F11; 9.8 says what changed per
finding), `trusted-review-evacuate/`, `review-consolidated-3/`,
`review-pending-edits/`, `review-in-force/`; for the bound rule's
passages of 6.1, `review-bound-rule/`). 6.1 is the `[[assumption]]`
`sandbox_gc_sweep_verdicts` of `verified/CONTRACTS.toml` (whose entry
points here for the full text); the scope changes of 6.2, in the combined
wording of EVACUATE.md 9.8's list, are applied to CONTRACTS.toml,
TRUSTED.md (sections 1, 10 and 12) and docs/sandbox-guarantee.md (branch
`integrate/collectors`); H-GC-R in
`verified/cxx/harness/heap_quota_rust.cc` is in force in the wording of
EVACUATE.md 9.8 scope change 5 (a).

### 6.1 The assumption `sandbox_gc_sweep_verdicts` (in force 2026-12-19 to 2026-12-26 for `sweepst::collect_sw`; not in force since: the name now denotes a different text, verified/CONTRACTS.toml)

**Scope.** A VM built with CMake TOIT_SANDBOX_RUST_GC_SWEEP (hosts only:
`verified/CMakeLists.txt` refuses the option for embedded builds, there is
no Kconfig for it; default off; the experimental device build
`TOIT_SANDBOX_RUST_GC_EXPERIMENT` is outside this text's scope); a heap
selected by `TOIT_SANDBOX_GC=
rust-sweep` (untrusted processes) or `rust-sweep-all` (every format-2
process: trusted ones as for `rust-inplace-all`, outside the sandbox
guarantee); a full collection that the policy (`TwoSpaceHeap::
rust_sweep_decide`) decided to sweep, made by `toit_gc_collect_sweep`
(`entry::collect_sweep`) with the tables the compacting entry gets, built
by the same code. **Not combined with the tail-nursery modes**
(`rust-inplace-gen*`, `gen_`): the selection gives one mode per run, and
`enable_copying_gc` refuses a heap with both `gen_` and `rust_sweep_`
(`FATAL`); a heap with both is outside this text. **Combined with the
proved minor collection** only in the `rust-minor-sweep[-all]` and
`rust-minor-evacuate[-all]` selections (CMake TOIT_SANDBOX_RUST_GC_GEN
with this option, hosts): there a full collection the policy decided to
sweep is in this text's scope, with (S4) as verified/gc/GENSWEEP.md 7.1
item 5 says while generations are active and *Across processes*
qualified as its item 7 says; what the minor collection then takes over
is T2 (GENERATIONAL.md section 9).

> `requires`: a collection of the heap of a process selected as above by
> `toit_gc_collect_sweep`, under the heap's lock with the process not
> running; the call returned `r`, and the tables hold the new tops
> `tused[0..nf)` (one per page of the table, any of them 0) and the
> verdicts in word 3 of every node.
>
> `ensures`:
> **(S1)** the C++ wrote every root value back into the slot it was read
> from.
> **(S2)** It called `ObjectHeap::rust_gc_apply_verdicts` once, after
> (S1), with the node and external arrays it filled before the call, and
> so acted on each verdict as `sandbox_gc_verdicts` states: KEEP (0) wrote
> the key and lambda words back into the node; QUEUE (1) did the same and
> moved a registered node to the end of `runnable_finalizers_` after the
> nodes already queued; DELETE (2) unlinked and deleted the node; FREE (3,
> VM nodes only) freed the key's external block with the address and
> accounted size read before the call (`VmFinalizerNode::
> free_external_memory`, which lowers `external_memory_`) and deleted the
> node; any other verdict stops the VM.
> **(S3)** It stopped the VM if `r == 0` (the page table was refused;
> nothing was written), if a new top is not a word index of its page
> (`tused[i] >= pw`: the sentinel would lie outside it), or if the live
> words `r - 1` exceed the sum of the new tops. Otherwise the heap's page
> list is exactly the pages whose new top is non-zero, in table (address)
> order, each with the chunk-end sentinel at its new top (its start plus
> `tused[i]` words), then, if some page has top 0, at most one such page,
> the first in table order, kept empty with a sentinel at its start:
> always when no page has a non-zero top, otherwise when
> `keep_spare_page` agrees; every other page's chunk was freed exactly
> once (to the trusted heaps' page pool when the collection retains, else
> to the system heap).
> **(S4)** The allocation page is the list's last page: the page of top 0
> kept by (S3), with the top at its start, if there is one; else the last
> page with a non-zero top, with the top at its new top. The limit is that
> page's end (or less, under the test knob `TOIT_SANDBOX_GC_STRESS`). If
> tail reuse is on (`rust_gc_reuse_tail`, host knob
> `TOIT_SANDBOX_GC_REUSE_TAIL`, default off) and a page of top 0 was kept
> beside pages with a non-zero top, the reopenable tail is the last page
> with a non-zero top at its new top; otherwise there is none. The pages
> taken since the collection count 1 with such a spare page, else 0.
> **(S5)** `Space::size` is the pages of the list (those with a non-zero
> top, plus the page of top 0 if kept: at least one, at most the `nf`
> pages before). `copying_waste_` is set to the bytes below the tops that
> are not live, `(sum of the tops - (r - 1))` words (each sweep replaces
> it; a compaction of the heap sets it to 0; a skipped collection leaves
> it and the heap unchanged); `new_space_used` is then the live bytes,
> `(r - 1)` words, plus the bytes allocated since. The heap quota and the
> sandbox heap floor read pages and external memory only
> (`ObjectHeap::reserved_heap_bytes`, `max_external_allocation`), never
> `copying_waste_`, so the fillers count against them; the waste is read
> only by the policy's trigger, the diagnostics, `total_bytes_allocated`
> and the process statistics. Apart from the FREE refunds of (S2), the
> glue changes no external counter, no limit and no old-space page.
> **(S6)** Every page's mark bits are cleared before the collection
> returns (the next owner of a freed chunk finds them clear; the collector
> itself needs no initial value of them: `mark::mperm`).

**What backs each clause.** Tags: *proved* (Verus, both widths),
*model-checked* (ESBMC 8.6, bounded; a tag names only jobs that have a
verdict, and says what they run), *run-time checked* (a check in the VM
that stops it), *tested*, *reviewed*, *assumed* (a named hypothesis).
The harness is `verified/cxx/harness/gc_rebuild.cc` in its sweep mode: the
VM's `TwoSpaceHeap::collect`, `SandboxRustCollector::collect` (both
branches), `apply_sweep` and `rust_sweep_decide`, extracted from src/;
the collector is its contract widened (any return value, any new tops, 0
among them anywhere, any root values); one root, one VM node; any
previous waste within the bytes below the tops (review F9).

**Verdicts there are** (9.7 has the times and logs; the second review,
`opentoit-sandbox-artifacts/trusted-review-evacuate/README.md`, finding
A1). **(a)** At gc/sweep-s1 668b0345d (after the first review round's
changes F4, F9; log `gc-sweep/s1/logs/mc-r3.log`):
- `gc-rebuild-sweep/ILP32`, one page: 1627 properties passed (392 s), its
  seven mutants each violating exactly its property (`-window`, `-waste`,
  `-keep`, `-sentinel`, `-live`, `-hard`, `-roots`);
- `gc-rebuild-sweep/LP64`, one page: 1626 passed (1312 s, 6.1 GB);
- `gc-rebuild-sweep-two/LP64`, two pages: 1629 passed (6929 s, 8.6 GB);
- `gc-rebuild-sweep-two/ILP32`: 1630 passed (1396 s);
- mutant `gc-rebuild-sweep-two-spare/ILP32` violates "pages: every other
  page freed exactly once, no kept page" (no LP64 mutant is defined);
- `gc-rebuild-sweep-three/ILP32`, three pages: 1630 passed (1912 s,
  6.0 GB);
- `gc-rebuild-sweep-three/LP64`: **no verdict** (out of memory at 12 GB
  after 80 s).
The harness changed after 668b0345d (the evacuation's additions, the heap's
page count `nf_h` became the table's `nf_t`; in the sweep mode the same
pages), so (a) is not a verdict on this branch's harness. **(b)** At
bb84c1a70 (this branch: the evacuation's harness, whose sweep mode is
compiled without its `#ifdef TOIT_SANDBOX_RUST_GC_EVACUATE` additions):
no verdict at that commit; later harnesses have verdicts below: one page at
ILP32 in (c) and (d) (the fast tier), the other configurations in (e). A tag
below names (a) unless it says (e). On one page the following never happen
(review F1): a page
freed or pooled, `keep_spare_page` called, a spare page beside a kept page
(the tail, `copying_pages_since_gc_ == 1`), two kept pages in order, a page
of top 0 between kept ones; two pages cover all but the last, three pages
the last.

| clause | backing |
|---|---|
| S1 | *model-checked* (one and two pages at ILP32 and LP64, three pages at ILP32 and, (e), LP64): group "results", the sweep branch's write-back loop; mutant `-roots`. *Proved*: the values written back are the ones read (`sw_done`: `hide_ok`, `weak_ok`, `fin_done` keep `addr`, and the placement is the identity). *Tested*: verify mode (every root a kept object). |
| S2 | *model-checked* (one and two pages at ILP32 and LP64, three pages at ILP32 and, (e), LP64): `rust_gc_apply_verdicts` called once, after the roots, with the arrays filled before (a stub there; the existing `gc-nodes*` jobs, approved, check what that function does with each verdict, whoever calls it). *Proved*: the verdicts are those of `fin_done` for the identity placement (`icollect::lemma_fate_ip`). *Reviewed*: FREE's address and size are read before the call (`rust_gc_fill_nodes`, shared by both entries). |
| S3 | *run-time checked*: `r == 0`, a top `>= pw` and live words above the tops' sum stop the VM (`FATAL`); the last two are *proved* never to happen (`swept` gives `e <= pw - 1`; `collect_sw` ensures `lw <= stops`). *Model-checked* on one page (ILP32 and LP64): a page with a non-zero top kept with its sentinel, a page of top 0 kept as the empty page when it is the only one; mutants `-keep`, `-sentinel`, `-live` (`-live` found the defect fixed by 7e38e622c). *Model-checked* on two pages (ILP32 and LP64): freeing and pooling, `keep_spare_page`, the spare page beside kept pages, the order of several kept pages; mutant `-two-spare` (ILP32 only). *Model-checked* on three pages (ILP32 and LP64, (e)): a page of top 0 between kept ones. *Tested* beyond: sandbox ctests 196/196 and the host suite 1300/1300 in the sweep mode with the verify mode, which checks the list's pages and their tops after every sweep. *Proved* (collector side): a page with top 0 holds no marked object; no word of a marked object changed (`swept_all`). |
| S4 | *model-checked* on one page (ILP32 and LP64): the window at the last kept page's top, or at the empty page's start; mutant `-window` (it hits the branch without a spare page on one page). *Model-checked* on two pages (ILP32 and LP64): the window in a spare page beside kept pages and the reopenable tail (with tail reuse on); no mutant targets the tail property. *Proved*: the swept pages are tiled up to their tops (`lemma_swept_otiled`), so bumping from a top keeps them tiled. |
| S5 | *model-checked* on one page (ILP32 and LP64): `Space::size`, used bytes = live bytes, waste = tops less live, no counter or limit changed by the page glue (the verdicts stubbed), `total_bytes_allocated`; mutant `-waste`. *Model-checked* on two pages (ILP32 and LP64): `Space::size` with the spare page, `copying_pages_since_gc_` = 1 with it. *Proved*: `lw == tlive` (the sum of the marked objects' sizes). *Reviewed* (review F6): the waste's lifetime and its readers; the quota and floor read pages and external memory only. |
| S6 | *model-checked* on one and two pages (ILP32 and LP64) and three pages (ILP32 and, (e), LP64): every page's mark bits cleared (exactly once outside the verify mode; the harness stubs `verify_sweep`, so the verify mode's second clear is *reviewed*). |

Each "model-checked" above names (a)'s verdicts, which are of the earlier
harness; the same configurations have verdicts on the later harnesses too: one
page at ILP32 in (c) and (d), the others in (e). (c) At entry into force
(2026-12-19, branch
`integrate/collectors`, the code of `gc/consolidated-fixes` 6ae5f8189
and d47f4ebe4): the fast tier's `gc-rebuild-sweep/ILP32` with its
mutants: 0 of 1627 properties failed, and its eight mutants
(`-window`, `-waste`, `-keep`, `-sentinel`, `-live`, `-hard`, `-nopage`,
`-roots`) each violate their property; the slow `gc-rebuild-sweep*` jobs have
their verdicts in (e).
(d) The bound rule (`gc/bound-rule`, checked at e425b506a): the fast
tier's `gc-rebuild-sweep/ILP32` 0 of 1643 properties failed; its mutants
`-hard`, `-other`, `-nopage`, `-mark-rule`, `-sandbox-rule` each violate
a policy property. With the system process's exception (review of the
bound rule, A6 (b); `gc/device-combined`, DEVICE-GEN.md stage 12): 0 of
1644 failed, the precise `-mark-rule` (review B1) and the new
`-system-rule` each violate their property, and so does
`gc-sweep-tails-system-rule` (`gc-sweep-tails` 0 of 103 at both widths);
with the exception lifted only when the waste rule counts the tails
(2026-12-20; the harness's `tails_system_rule` for both decisions, its
exemption of the other two properties narrowed to the growth mark and a
refused page): `gc-sweep-tails` 0 of 103 at LP64 and ILP32, and
`-system-rule` and the new `gc-sweep-tails-system-knob` (the exception
lifted by the knob alone, the code before) violate `tails_system_rule`
at both widths; `gc-rebuild-sweep/ILP32` 0 of 1644, its 12 mutants
killed;
on this text's code (`integrate/collectors-3`, its harness and code since d81eb7d62): 0 of 1644
failed, and each of its 12 mutants violates its property. (In force since
2026-12-19 by independent review, `review-bound-rule/`.) (e) The slow-tier run
of 2026-12-20 and 2026-12-21 on 93a24ebd6 (harness and code with the bound
rule and the system process's exception): `gc-rebuild-sweep/LP64` 0 of 1643
properties failed, `-sweep-two` 0 of 1647 (ILP32) and 0 of 1646 (LP64),
`-sweep-three` 0 of 1647 (ILP32) and 0 of 1646 (LP64; 12.7 GB); the mutant
`-sweep-two-spare/ILP32` violates "pages: every other page freed exactly once,
no kept page"; and the evacuation's jobs (EVACUATE.md 9.8 (e)), among them the
mutants `gc-rebuild-evac-nopage` and `-evac-nopage-forced`, which violate
"policy: no evacuation right after a refused page".

**The policy and the heap quota** (not a clause; what "no out-of-memory
regression" may claim):
- *Per heap* the claim holds because every refusal comes after a
  try-hard collection: an object allocation (`v2_allocate`), a stack
  growth (`v2_grow_stack`), a primitive's allocation including an external
  allocation and a received message (`v2_primitive_failed`), and the C++
  interpreter's (`Interpreter::gc` callers) all go through the
  three-attempt GC-and-retry loop, whose second attempt calls
  `Scheduler::gc(..., try_hard = true)`, which ends with
  `process->gc(true)`; `rust_sweep_decide(true, ...)` compacts; the third
  attempt refuses without collecting. So a heap is refused only right
  after a compaction of itself, holding exactly its live objects. **The
  refusal step may differ from compaction alone's** by page-tail packing:
  the compaction packs the live objects in their address order and each
  page of the result loses a tail smaller than its next object, and sweeps
  change that order (nothing slides; the spare page is the first page of
  top 0 in address order, which can lie below kept pages, where a
  compaction keeps page `tn` after them; other pages are freed, so later
  pages come from other addresses). EVACUATE.md 9.4 measured this order
  dependence after evacuations: up to 0.25 % (2021-2027 against 2026,
  991-994 against 992). Every refusal still follows a try-hard
  compaction. *Reviewed* (the loops in `interpreter_v2.cc`,
  `interpreter.cc`, `interpreter_run.cc`); *measured*, not guaranteed,
  for the step: `tests/sandbox/rust-gc/sweep-refusal-test.toit` (object
  allocation, external allocation, stack growth, a received service
  reply; with the waste trigger and the minimum off, each run fits at
  90 % of the step at which the compacting collector refuses it and, run
  to twice that step, is refused within 1 % of it) and `sweep-test.toit`'s
  quota scenario (refused within 1 % of the step). Both also require a
  try-hard compaction somewhere in the run's trace, not that it directly
  precedes the refusal. In the recorded runs (2026-12-21) the step was the
  compacting collector's on the 64-bit host; on the 32-bit host build with
  32 KB pages it was one earlier on the object path and in the quota
  scenario (2156 against 2157) and the same on the other three paths. A
  measurement, not this argument. The other compaction rules (the quota, the
  floor and the growth mark, a refused page, the waste trigger) are
  optimizations. For a trusted heap the bound rule
  (`TOIT_SANDBOX_GC_BOUND_RULE`, default 1;
  verified/gc/DEVICE-GEN.md stage 11) drops one of them: the system heap
  below the growth mark is no bound for a full collection of a trusted
  heap that neither tries hard nor is made for another process; the later
  rules decide (the quota, a forced decision, the minimum size, the
  evacuation and waste rules). The value 2, a measurement setting, also
  drops a page refused to a trusted heap; 0 is the rule before. The
  system process's heap keeps every bound (the rule 0) unless the waste
  rule counts its old pages' tails: `TOIT_SANDBOX_GC_WASTE_TAILS` 1 or 2
  in a VM built with CMake TOIT_SANDBOX_RUST_GC_GEN, and generations
  active for that heap (the minor modes; review of the bound rule, A6 (b):
  the system process's out-of-memory restarts a device). The same
  predicate decides both (`tails_counted` in `rust_sweep_decide`; since
  2026-12-20, finding 1 of the independent check: before, the knob alone
  lifted the exception, so in `rust-sweep-all` or `rust-evacuate-all` with
  the knob set the system process's heap got the bound rule without its
  tails counted; now it keeps rule 0 there). After a refused page no evacuation is
  chosen, forced or not. A sandboxed heap's bounds are the same under
  every value. The model-checked policy properties (harness
  `check_bound_rule`, the rule's value and the process kind symbolic: "a
  collection that tries hard compacts", "a collection for another process
  compacts", "a trusted heap at a bound the bound rule keeps compacts", "a
  sandboxed heap at a bound compacts", "the system process's heap at a
  bound compacts unless its tails count as waste" (in the `gc-rebuild-*`
  jobs, built without generations, unconditional; with the knob:
  `gc-sweep-tails`' `tails_system_rule`), "no evacuation right after a
  refused page") restate the code's own conditions; the first,
  with the retry loops (*reviewed*), is what the claim rests on, the
  others are no evidence for it. Verdicts: (d) above. (The bound rule's
  passages of this section: in force since 2026-12-19 by independent
  review, `review-bound-rule/`.)
- *Across processes* the claim is weaker, and this is a real difference
  from compaction alone. A collection made for another process (a target
  of a cross-process, idle-process or floor collection, its process
  suspended) compacts the heaps it reaches (`SWEEP_OTHER`), and every
  full collection of a sandboxed heap while the system heap is below the
  growth mark compacts (so does the system process's heap unless the
  waste rule counts its tails: *Per heap*). A trusted heap
  below the growth mark compacts there only when it tries hard, is
  collected for another process, is at a bound the bound rule keeps for it
  (a page or an external allocation refused to it; for the system
  process's heap every bound unless the waste rule counts its tails), or
  by the later rules (*Per heap*); otherwise
  its sweeps return its empty pages and keep their fillers, the tails of
  its kept pages and its stacks' slack. What takes those back is a
  collection made for another process: a sandbox refused a page at the
  floor collects every process it can claim, trying hard, in its retry's
  second attempt (already in its first through `rust_gc_cross_due` where
  the cross interval is on: by default not in `rust-sweep-all` and
  `rust-evacuate-all`); a sandbox start short of memory fails once with
  `CROSS_PROCESS_GC`, whose retry collects every process trying hard, and
  is refused if still short; a message refused at the floor is not
  retried and collects only the processes idle for a second
  (`Scheduler::collect_idle_for_floor`, at most once a second). On hosts
  the simulated system heap counts the sandboxed heaps only
  (`Process::count_simulated_heap`): no collection of a trusted heap
  changes what the floor and the growth mark see there. A heap that such
  a collection does not reach (its process not preempted within the 1 s of
  `Scheduler::gc`, or another cross-process collection under way) keeps
  the fillers of its last sweep, where compaction alone would have left
  none (it keeps its garbage either way). **Bound**: that heap's waste is
  the dead words below the tops of the pages that kept a live object at
  its last sweep. The trigger does not bound one sweep's waste; it bounds
  the waste a sweep may carry over: a heap whose last sweep left at least
  max(1 page, 1/8 of its kept pages) compacts at its next collection.
  The free tails of the kept pages (above their tops) are not in this
  waste; with generations the waste rule counts them for every heap with
  `TOIT_SANDBOX_GC_WASTE_TAILS=1` and for the system process's heap only
  with `=2`. Measured (9.5, the large workloads with the default
  policy): at most
  16.3 % of a heap's live plus waste bytes after a sweep, 6.6 % on
  average over 1035 sweeps of heaps above 2 MB. Stated as a measured
  bound, not a guarantee.
- *Stack slack*: sweeps do not shrink stacks (`Ctx::smin` is the largest
  word; `sweepst::lemma_no_shrink`), and the waste counts fillers only, so
  the trigger does not see a stack that a compaction would shrink. Known
  difference, bounded per task stack by its size, at most one page
  (`TOIT_PAGE_SIZE` less the sentinel: a stack must fit in one page), until
  the heap's next compaction; per heap it costs no refusal (the try-hard
  rule above). Not counted towards the trigger: the glue does not know a
  stack's slack without walking the stacks.

**Not covered.** Heaps of more pages, roots or nodes than the jobs'
(*reviewed*, as for the compacting jobs): more than three pages; the
generational glue (a minor
collection over swept pages; stage S3); devices (the CMake option does not
exist there; default device builds unchanged, 9.6; the experimental device
build, Kconfig `TOIT_SANDBOX_RUST_GC_EXPERIMENT`, is outside this text's
scope); the knobs beyond the jobs'
symbolic values; the diagnostics; allocation after the collection
(`copying_allocate_slow`: it appends pages or reopens the tail of (S4), so
nothing is allocated below a kept top: *model-checked*, bounded, for one
allocation step from a sweep's state, `heap-quota-swept-grow`; *reviewed*
beyond). **Assumed**
(named, unchanged): `entry::derive`'s postcondition; `sandbox_gc_roots`
(with the scope change of 6.2); `sandbox_gc_verdicts` for the heap's
compacting collections and for `rust_gc_apply_verdicts` itself.

### 6.2 Scope changes in approved texts (old and new wording; applied)

Made together with 6.1 on branch `integrate/collectors` (2026-12-19), in
the combined wording of EVACUATE.md 9.8's list where both change the same
sentence.

1. **CONTRACTS.toml, `sandbox_gc_roots.requires`.**
   Old: "a collection of the heap of an untrusted process by
   toit_gc_collect_inplace (TOIT_SANDBOX_RUST_GC), under the heap's lock
   with the process not running".
   New: "a collection of the heap of an untrusted process by
   toit_gc_collect_inplace (TOIT_SANDBOX_RUST_GC) or, in a VM built with
   TOIT_SANDBOX_RUST_GC_SWEEP, by toit_gc_collect_sweep, under the heap's
   lock with the process not running". (Its `ensures` is about the root
   and node arrays the glue builds, the same code for both entries.)
2. **CONTRACTS.toml, `gc_equiv_trans` note**, the sentence "each such
   collection is proved to be a spec collection (icollect::collect_ip's
   ip_done composed with bridge::lemma_spec_collection_core_ip_w: gc_steps)".
   New: "each such collection is proved to be a spec collection: a
   compacting one by icollect::collect_ip's ip_done composed with
   bridge::lemma_spec_collection_core_ip_w, and, in a VM built with
   TOIT_SANDBOX_RUST_GC_SWEEP, a sweeping one by sweepst::collect_sw's
   sw_done composed with the same theorem (swbridge::lemma_sw_spec)
   (gc_steps)", and "resting on ... the assumptions sandbox_gc_roots and
   sandbox_gc_verdicts" gains "and, for a sweep, sandbox_gc_sweep_verdicts".
3. **CONTRACTS.toml, `stack_copy_equiv` note**: "verified/gc's collector
   proves the premise same_abstraction for every stack it shrinks
   (shrink::lemma_same_abstraction; both of its collectors)". New: the same,
   with "; a sweep shrinks no stack (sweepst::lemma_no_shrink)" appended,
   and the closing list "(entry::derive, sandbox_gc_roots,
   sandbox_gc_verdicts)" gains "sandbox_gc_sweep_verdicts".
4. **CONTRACTS.toml, `prim_retry` note**, its last sentence: "... the
   collections between the failed call and the retry (vm_equiv(b, b2)) are
   verified/gc's in-place collector, proved to be spec collections as
   stated at gc_equiv_trans (entry::derive, sandbox_gc_roots,
   sandbox_gc_verdicts)". New: "... are verified/gc's in-place collector,
   compacting or (TOIT_SANDBOX_RUST_GC_SWEEP) sweeping, proved to be spec
   collections as stated at gc_equiv_trans (entry::derive, sandbox_gc_roots,
   sandbox_gc_verdicts, sandbox_gc_sweep_verdicts)".
5. **`verified/cxx/harness/heap_quota_rust.cc`, H-GC-R** (header, lines
   48-55). Old: "TwoSpaceHeap::collect keeps a non-empty subset of the
   copying space's pages (none added: the proved collector has no
   to-space, its entry verified/gc entry::collect_inplace ensures `tn == 0
   || 1 <= tn <= nf`; the glue SandboxRustCollector::collect keeps pages
   0..tn of its table and at most page tn as the spare page and frees the
   others: reviewed)". New: "TwoSpaceHeap::collect keeps a non-empty subset
   of the copying space's pages and adds none (the proved collector has no
   to-space; its entries return `tn == 0 || 1 <= tn <= nf`
   (collect_inplace) or keep every page of the table with its new top
   (collect_sweep); the glue keeps pages 0..tn of its table and at most page
   tn as the spare page after a compaction (sandbox_gc_verdicts), the pages
   with a non-zero top and at most one page of top 0 after a sweep
   (sandbox_gc_sweep_verdicts), and frees the others: model-checked,
   gc-rebuild-*, bounded)". The inductive step uses only "a non-empty
   subset, none added", which docs/sandbox-guarantee.md already says
   (around line 1403, unchanged); its evidence pointer (around line 326:
   "model-checked for heaps of up to two pages, ESBMC gc-nodes-* and
   gc-rebuild-*") gains "and, for a sweep, gc-rebuild-sweep* (the pages
   and verdicts named in sandbox_gc_sweep_verdicts' tags)".
6. **TRUSTED.md section 10, E1**: "the heap is well formed between
   collections (the C++ heap invariant, as for the copying collector)".
   New: "the heap is well formed between collections (the C++ heap
   invariant, as for the copying collector; in a VM built with
   TOIT_SANDBOX_RUST_GC_SWEEP the pages kept by a sweep also hold one-word
   fillers, `FreeListRegion::single_free_word_header()`, between and before
   objects below their tops, which every C++ heap walker accepts; the
   collector reads no word outside an object: `from_ok` constrains object
   words only, and trace, places, update and slide go by mark bits)". And
   the paragraph "What the C++ does with the results" gains: "after a sweep
   (toit_gc_collect_sweep): the assumption sandbox_gc_sweep_verdicts".

Added after the second review (finding A3; the evacuation's list,
EVACUATE.md 9.8, extends each of these with its own entry, and gives the
combined wording where both change the same sentence):

7. **TRUSTED.md section 10, its first paragraph.** Old: "the heap of an
   untrusted process has the copying mode's shape and every collection of
   it is one call of the C function `toit_gc_collect_inplace` (entry.rs)
   from `SandboxRustCollector::collect`". New: "... every collection of it
   is one call of the C function `toit_gc_collect_inplace` (entry.rs) or,
   in a VM built with TOIT_SANDBOX_RUST_GC_SWEEP, of `toit_gc_collect_sweep`,
   from `SandboxRustCollector::collect`, as the policy decides
   (`TwoSpaceHeap::rust_sweep_decide`)".
8. **TRUSTED.md section 10, E1**: "`smin` the C++ shrink room" becomes
   "`smin` the C++ shrink room (the sweeping entry passes `usize::MAX`
   itself: no stack shrinks)".
9. **docs/sandbox-guarantee.md "Heap jobs" (around line 1477) and
   `verified/core/TRUSTED.md` line 1650**: "The collector itself is proved
   to add no page (`entry::collect_inplace` ensures `tn == 0 || 1 <= tn <=
   nf`, ...)" and "H-GC-R, a hypothesis whose collector part is proved,
   `entry::collect_inplace`'s postcondition `tn <= nf`" each gain the
   sweep: "(the sweeping entry keeps every page of the table with its new
   top, `entry::collect_sweep`; the glue keeps a subset: sandbox_gc_sweep_
   verdicts (S3))". For a sweep the fact is structural (the entry writes
   `nf` tops; the glue keeps a subset), not a postcondition about `tn`.
10. **TRUSTED.md section 1, the page source (lines 56-60)**: "no
    `PageSource` implementation is linked into the VM (the VM links the
    in-place collector, which has no to-space: its entry
    `entry::collect_inplace` is proved to keep at most the `nf` pages it
    had ...)" gains "; the sweeping entry keeps the table's pages, so its
    reservation of pages is 0 as well".
11. **The trust inventories** (`verified/gc/TRUSTED.md`'s table, the row
    "The VM's entry (section 10)"; docs/sandbox-guarantee.md around line
    2059, "gc (4) ... 1 `plain_rust_item` (the C entry
    `toit_gc_collect_inplace`)"): the forwarder `toit_gc_collect_sweep` is a
    further `plain_rust_item` of a VM built with TOIT_SANDBOX_RUST_GC_SWEEP
    (verified/TRUSTED.toml has it): "gc (4; 5 in the hosts'
    sweeping build) | ... (the C entry `toit_gc_collect_inplace`; and
    `toit_gc_collect_sweep` in that build)".
12. **CONTRACTS.toml, the comment above the gc assumptions (lines
    152-158)**: "what the glue ... must do around the call of
    toit_gc_collect_inplace" gains "(and, in the hosts' sweeping build, of
    toit_gc_collect_sweep: sandbox_gc_roots as amended, and
    sandbox_gc_sweep_verdicts, instead of sandbox_gc_verdicts)".
13. **If this text is approved from gc/sweep-s1** rather than from this
    branch: merge c72600261 first (the approved text's mutant
    `gc-rebuild-roots` does not apply on gc/sweep-s1, log mc-r3: its
    mutation matched the sweep branch's write-back line as well).

## 8. Stage S2: the marker (branch gc/marker-speed)

### 8.1 Where the marker's time goes ([measured])

Measurement-only builds (`gc-sweep/scripts/measure-marker.patch`: the phase
timers, the mark-stack size as a compile-time constant, a direct page
table built by the glue and a "guess" mode, both behind `TOIT_GC_PTAB`;
`scripts/build-ms.sh`, `marker-matrix.sh`; logs `logs/mm-*.txt`,
`logs/mg-*.txt`). Medians of 5 runs, modes interleaved per run. The
machine was busier than for section 1 (absolute times up to 1.3x higher
there, and two outlier batches at 128 MB): compare within a table.

Mark time, ms (binary search / direct page table):

| stack | 6.6 MB | 26.4 MB | 105.6 MB | rescans (6.6 / 26.4 / 105.6 MB) |
|---:|---|---|---|---|
| 64 | 4.51 / 2.56 | 32.5 / 17.9 | 151.7 / 103.6 | mostly 1 / 1-2 / 1-2 |
| 256 | 5.23 / 3.16 | 23.7 / 13.4 | 155.6 / 80.2 | 1 / 1 / 0-2 |
| 1024 | 3.42 / 1.90 | 17.1 / 10.8 | 77.9 / 44.7 | 0 / 0 / 0 |
| 4096 | 3.83 / 2.26 | 17.4 / 12.5 | (outlier) / 42.1 | 0 / 0 / 0 |

- The page lookup: the direct table cuts the marker by 40-45 % at every
  size and stack, and the heap update by 30-45 %, the slide by 15-35 %
  (they look up every reference too).
- The stack: 1024 entries remove every rescan on all three heaps; 256 do
  not; 4096 gains nothing over 1024.
- Both: the marker at 1.9 / 10.8 / 44.7 ms, against the C++ marker's 3.5 /
  13.0 / 50.1 ms (section 1.1, quieter machine): on par or faster.
- A third cost? callgrind of a full collection run at 26 MB
  (`callgrind/ms64-large32.out`, `ms4096pt-large32.out`, 3 rounds):
  with the 64-entry stack 93 % of the trace's instructions are in
  `rescan`, and `space::find_page` is 33 % of the marker's; with 4096
  entries and the table the trace drops from 3.60 G to 0.90 G
  instructions, and what is left in `empty_stack` is the mark-bit and word
  reads (0.32 G), the marker itself (0.28 G) and the remaining lookup
  (0.21 G). Header decoding and the class table (`layout.rs`) are visible
  only in the placement, update and slide (0.17-0.19 G each), not in the
  marker. No third cost worth a change in the marker.
- Page address distribution (LP64 host, 32 kB pages, single-process
  benchmark heaps): the span of the page addresses was exactly the number
  of pages at every collection (265, 1057, 4228 pages): the pages are
  contiguous. The 32-bit host with 4 kB pages was not measured (no such
  build in this stage).
- The guess instead of the table (`logs/mg-*.txt`, 1024-entry stack): the
  guess (the page the word would be in if the pages were contiguous from
  the first, one division, checked against the page table) was as fast as
  the table or faster (mark 3.09 vs 3.71, 12.9 vs 15.8, 67.0 vs 92.8 ms in
  the same batch).

### 8.2 What was proved and committed

Decided: **compile-time host settings instead of caller-supplied storage**.
A caller-supplied mark stack or page table needs the permissions of that
storage from the C++, i.e. a new clause in `entry::derive`'s `entry_ok` (a
trusted addition), and an entry signature change that alters the device
code. Two crate features, set only by host builds (staticlib feature
`sandbox-gc-host`, chosen by `verified/CMakeLists.txt` when not embedded):

- `large-mark-stack`: `mark::MSTACK` is 1024 instead of 64 (the array lives
  on the collecting thread's stack: 8 kB on LP64; `lemma_mask` proved for
  both values);
- `page-guess`: `space::find_page` first calls `pguess::guess_page` (new
  module) and returns its page if the guess holds the word; else the binary
  search as before. `find_page`'s contract is unchanged; the guess uses no
  memory and nothing new is trusted (it is checked against `ftab`, which is
  already E1).

So no statement changed (`itrace::traced`, `collect_ip`, `collect_sw`,
`minor_collect` verify as before, in both configurations), and **the device
code is identical** (devices build without the features; checked with
`cmpcode.sh`, section 8.4). On a heap whose pages are not contiguous (other
processes' pages in between) the guess misses and the binary search runs:
one division and one table read more per lookup, no less correct. A real
table (built and checked by verified code) would handle sparse heaps, at
the price of a storage permission from the C++ (a derive clause): only if
multi-process hosts show interleaved pages.

*Update (LOOKUP.md, branch gc/page-lookup):* they do (2-4 processes: as
many holes as pages or more, the guess hits 0-1 %), evacuations leave
holes in single heaps, and a word outside every from-space page (17-28 %
of the lookups on mixed, 91 % on hog) also paid a full binary search.
Host feature `page-bracket`: behind the unchanged guess, a cold
out-of-line bracketed search (page 0, the guesses from below and above,
then the binary search; dense holes go to the binary search at once),
proved under `find_page`'s contract, no new input or derive clause.
Measured: single heaps mixed -13..-25 %, hog -55..-68 %, contiguous
within 1 %; several interleaved heaps +23-35 % (LOOKUP.md 5, 7).

### 8.3 Host numbers after the change ([measured], `logs/after-*.txt`)

Committed host settings (`build/bins/feat`) against the previous build
(64 entries, binary search), interleaved, 5 runs, busy machine:

| live | mark before / after | places | update before / after | slide before / after | total before / after |
|---:|---|---:|---|---|---|
| 6.6 MB | 4.14 / 3.69 | 1.9 | 2.77 / 1.87 | 2.97 / 2.40 | 11.75 / 9.81 ms (-17 %) |
| 26.4 MB | 29.7 / 14.3 | 7.1-7.5 | 12.8 / 7.6 | 13.5 / 9.6 | 63.5 / 38.6 ms (-39 %) |
| 105.6 MB | 135.0 / 56.1 | 27.3-28.8 | 56.5 / 31.0 | 60.3 / 38.9 | 280.8 / 153.5 ms (-45 %) |

The compacting collection is now 1.45-1.49 ms per MB live at every size
(was 1.78-2.66), against the C++ compacting collection's 1.0 ms/MB.

The sweeping collection (`collect_sw`) has no glue hook yet (stage S1), so
its pause is an **estimate**: the marker as measured after the change,
plus the sweep at 0.5-1x the placement, plus the glue: about 4.6-5.6 ms,
18-21 ms and 70-83 ms at 6.6 / 26.4 / 105.6 MB live, against the C++
mark-sweep's 3.9 / 14.5 / 56.6 ms (section 1.1): 1.2-1.5x.

### 8.4 Checks

See section 7 (updated for this branch).

## 7. Checks of this stage

- `verified/gc/check.sh`: all sections pass, 653 verified at both widths.
- `verified/check.sh --only verus,verus32,verus-cargo,verus-gc,rlimit-margin,audit`:
  passed (spec 1277, core 1369, core-split 1371 at 64 bits; 1277/1371/1373
  at 32; cargo core 1369; gc 653 at both widths; rlimit margin passed, the
  largest gc function is still `fin::fin_node` at 39.8 %, none of the new
  functions is in the top 10, so each is below 33 %; audit passed: the gc
  escape hatches unchanged, 16 `assume_new` and 1 `external_body`, all in
  `entry::derive`). `verified/THEOREMS.txt` regenerated (one new entry,
  `sweep::lemma_swept_otiled`).
- Device code: `gc-generational/cmpcode.sh WT 9897dd143`: the device
  staticlib with the collector disassembles identically after
  normalization for xtensa-esp32-none-elf (toolchain toit-esp) and
  thumbv7m-none-eabi (.text 120845 and 107174 bytes, as at the base): the
  new modules are not linked.

Branch gc/marker-speed (stage S2, commit 7f5750d5e):

- `verified/gc/check.sh` verifies the crate four times (gc, gc-host, gc32,
  gc32-host: without and with the host features): 654 verified, 0 errors
  in each (653 + `pguess::guess_page`); a probe (`assert(false)` under
  `cfg(feature = "page-guess")`) failed only in the host runs, so the
  feature runs do see the feature code. Tests and no-panic sizes as
  before.
- `verified/check.sh --only verus,verus32,verus-cargo,verus-gc,rlimit-margin,audit`:
  passed; rlimit margin passed (largest gc function `fin::fin_node` 39.8 %,
  unchanged); audit passed (escape hatches unchanged).
- Device code: `cmpcode.sh WT 9dae5dc6b`: identical after normalization
  for xtensa-esp32-none-elf and thumbv7m-none-eabi (.text 120845 and
  107174 bytes): devices build without the features.
- Seed robustness: `gc-sweep/scripts/bench_crate.sh` (the gc-generational
  bench with an EXTRA argument), whole crate, crate names lib/toit_gc/zzz x
  seeds 0-3 x both widths, without and with the host features
  (`logs/bench-def.txt`, `logs/bench-host.txt`): 24 runs each, no function
  failed in any run; the widest functions are the existing ones
  (`places::lemma_inner_step` 17.5-41.1 %, `fin::fin_node` 11.6-39.8 %,
  `places::do_obj` 7.8-34.8 %); the touched and new ones: `mark::mark_val`
  8.1-11.2 % (8.1-9.9 % with the features), `mark::rescan` 2.4-3.4 %,
  `mark::empty_stack` 1.7-2.1 %, `space::find_page` 0.6-0.7 %,
  `pguess::guess_page` 0.1 %, `mark::lemma_mask` 0.0 %; the sweep modules
  `sweepst::lemma_sweep_objs` 4.2-4.9 %, `sweep::sweep_page` 2.2-4.2 %, the
  rest below 1.2 %.

## 9. Stage S1 and the prototype gate (branch `gc/sweep-s1`)

Side branch from `wip/collector-proofs` 9dae5dc6b; hosts only; the
proposed assumption and scope changes of section 6 were PROPOSED then (in force since 2026-12-19, section 6). Notes, scripts and logs:
`opentoit-sandbox-artifacts/gc-sweep/s1.md` and `gc-sweep/s1/`.

### 9.1 Rust (proved, both widths)

- **The live words.** `sweep::sweep_page` returns `(e, lv)` with
  `lv == places::lsum(h, mk, p, 0, pw)` (the sizes of the page's marked
  objects) and `lv <= e`; `sweep_pages` returns their sum `swlive::tlive`,
  at most the sum of the new tops `swlive::stops`, which is at most
  `nf * (pw - 1)`; `sw_done` gets the parameter `lw` and the conjunct
  `lw == tlive(hf, mk, pw, nf)`. New module `swlive.rs`: the specs, the
  count's step and end lemmas over the mark bits, and `lemma_pages_words`
  (the pages are disjoint in the address space, so `(i + 1) * pw` words fit
  a word: needed at 32 bits, where `ctx_ok`'s bounds alone allow 2^36).
- **The entry.** `entry::collect_sweep` = `derive(..., smin = usize::MAX,
  ...)` then `sweepst::collect_sw`; returns 0 (refused, nothing written) or
  one more than the live words (`r <= nf * pw`). **The claim of section 6
  holds**: `collect_sw`'s preconditions are a subset of `entry_ok` and
  `entry_ok` does not mention `smin` (Verus checks the call); the sweep
  needs nothing `derive` does not give. `derive` gives more than the sweep
  uses: the line words (E3: `lctx_ok`, `ltab_ok`, `lshape`), so the C++
  must still hand them over (it does: the same table code). C entry
  `toit_gc_collect_sweep` behind the crate feature `sweep` (TRUSTED.toml: a
  plain forwarding item like `toit_gc_collect_inplace`, marked PROPOSED then; in force since 2026-12-19);
  the VM's library gets it with the staticlib feature `sandbox-gc-sweep`.
- **No panic on the devices.** `check.sh`'s no-panic section links
  `toit_gc_collect_sweep` from a second build of the no-panic crate with the
  feature (the first build stays without it, so the other entries' sizes
  are a library's without the sweep): no panic machinery; riscv32imac 3476
  bytes, thumbv7m 3228 bytes (entry, check, trace, nodes, sweep); the other
  sizes unchanged (in-place collector 5056 / 4702).
- **Checks.** 671 verified at 64 and 32 bits (653 before); `check.sh` all
  sections; `verified/check.sh --only verus,verus32,verus-cargo,verus-gc,
  rlimit-margin,audit` passed (gc 671 both widths; no new function in the
  rlimit top 10, whose smallest gc entry is 33.0 %, so each new one is
  below it; audit: escape hatches unchanged, one new plain item listed).
  No assume, external_body or rlimit change.

### 9.2 C++ glue (CMake TOIT_SANDBOX_RUST_GC_SWEEP, hosts)

- Option `TOIT_SANDBOX_RUST_GC_SWEEP` (`verified/CMakeLists.txt`: needs
  TOIT_SANDBOX_RUST_GC, refused for embedded builds, default off), compile
  definition `TOIT_SANDBOX_RUST_GC_SWEEP` (`src/CMakeLists.txt`); selection
  `TOIT_SANDBOX_GC=rust-sweep` (untrusted) or `rust-sweep-all`.
- After a sweep (`SandboxRustCollector::collect`'s sweep branch and
  `apply_sweep`): the roots written back, the verdicts applied, the
  sentinels at the tops, the page list from the non-zero tops in table
  order plus at most one page of top 0 (always when none has a live
  object, else by `keep_spare_page`), the others freed (or pooled), the
  window at that page's start or at the last kept page's top, mark bits
  cleared.
- **Accounting, exactly**: `Space::size` stays the pages of the list (the
  kept pages and that one page), so the heap quota, the sandbox heap floor
  and the trusted heaps' policies count pages as before and the fillers
  count against the quota. `copying_closed_used_` keeps its meaning (the
  bytes below the tops of the pages closed for allocation, fillers
  included); a new field `copying_waste_` (the fillers' bytes, set by a
  sweep, 0 after a compaction) is subtracted in `new_space_used`, so the
  used bytes after a sweep are the live bytes plus what was allocated
  since (the generational old space's meaning after its sweep). The live
  words are checked against the tops' sum before they are turned into
  bytes (commit 7e38e622c: the model checker found that the first version
  shifted first, so an out-of-contract count could overflow past the
  check).
- **Policy** (`TwoSpaceHeap::rust_sweep_decide`): compact on try-hard;
  after a page refused at the floor or by the system, a refused external
  allocation (`system_refused_memory`); within a page of the heap quota
  (pages + external memory, as `reserved_heap_bytes`); below
  `TOIT_SANDBOX_GC_SWEEP_MIN_KB` (default 1024); when the last sweep's waste
  is at least max(1 page, 1/`TOIT_SANDBOX_GC_SWEEP_WASTE_DIV` of its kept
  pages) (default 8; 0 off). Test knob `TOIT_SANDBOX_GC_SWEEP_FORCE=compact|
  sweep`; `TOIT_SANDBOX_GC_SWEEP_TRACE=1` (a line per collection, a summary
  at exit) or `=/PATH` (the summary appended to a file, for test suites).
- **Verify mode** (`TOIT_SANDBOX_GC_VERIFY=1`, `verify_sweep`): every kept
  page walked object by object from its start to exactly its top (the
  sentinel there); the fillers are exactly the one-word filler and their
  bytes the waste, the objects' bytes the live bytes; every reference
  (roots, finalizer roots, fields of kept objects) the start of a kept
  object below a top (`RustGcChecker`); a reachability walk from the roots
  and the finalizer roots reaching only kept objects and all of them; the
  rest poisoned. (No std containers: the VM has no throwing operator new.)
- The counter-access gate parses the new configuration `host-rgc-sweep`
  (src/CMakeLists.txt's new block) and lists the new writer
  `SandboxRustCollector::apply_sweep` (and its call).

### 9.3 Tests

- `tests/sandbox/rust-gc/sweep-test.toit` (registered with the option),
  verify mode, scenarios: kinds (arrays, large arrays, byte arrays, large
  byte arrays, strings, maps, sets, floats, large integers, instances,
  lambdas, task stacks; interleaved live and dead, an eighth replaced per
  round, contents checked; 50 sweeps, 15 compactions), weak (weak maps and
  finalizers across 66 sweeps: held values stay, the others are zapped,
  every finalizer runs once), stack (tasks recursing 300 deep across 147
  sweeps and 18 compactions), sequence (sweep, compaction by the waste
  trigger, sweep: 131 sweeps, 127 waste compactions with a small heap and
  the minimum off), quota (an untrusted container at a 3 MB quota with
  half-dead fragment pages and the waste trigger off: a program that fits
  with the compacting collector fits (the policy compacted at the quota or
  on try-hard); one that does not is refused at the same chunk, 2026, with
  both collectors).
- Sandbox ctests with `TOIT_SANDBOX_GC=rust-sweep-all`, verify mode,
  `TOIT_SANDBOX_GC_SWEEP_MIN_KB=0` (sweeps wherever the policy allows):
  **196/196** (379 process summaries: 4733 sweeps; compactions: try-hard
  2468, quota 3875, bound 25, waste 1626).
- `verified/gc/check.sh` tests: 32 per width (unchanged; the crate's tests
  do not exercise the entry).
- The whole host ctest suite in the new mode (as `--only rust-gc-all`):
  section 9.7.

### 9.4 Model checker (ESBMC 8.6)

Harness `verified/cxx/harness/gc_rebuild.cc` with a sweep mode (compiled
with `-DTOIT_SANDBOX_RUST_GC_SWEEP`): the collector's sweep contract
widened (any return value, any tops including 0 anywhere, any root values),
the policy real code (either entry may be called; the compacting
properties apply after a compaction, `check_sweep`'s after a sweep), the
inputs of the policy symbolic (reason, quota, external memory, last
allocation result, previous waste). Extraction (`mc-mutants/gc-rebuild.sh`)
adds `apply_sweep`, `rust_sweep_decide` and the reasons' enum inside the
configuration's `#ifdef`, so the existing jobs see the same code as
before. Jobs: `gc-rebuild-sweep` (one page; ILP32 fast tier, LP64 slow),
`gc-rebuild-sweep-two`, `gc-rebuild-sweep-three` (slow tier); mutants
(fast, ILP32, one page): `-window`, `-waste`, `-keep`, `-sentinel`,
`-live`, `-hard`, `-roots`; slow: `gc-rebuild-sweep-two-spare`. Verdicts: 9.7.

### 9.5 Measurements (the prototype gate)

Host build `build/host-sweepm` (TOIT_SANDBOX_RUST_GC, _SWEEP,
TOIT_SANDBOX_GC_PROTOTYPES) with the measurement-only patch
`gc-sweep/s1/scripts/sweep-phases.patch` (never committed: ticks around
check, trace and sweep in `collect_sw` and around check, trace, places
and finish in `collect_ip`; the C++ old-space phases; times in
**thread CPU time**, `CLOCK_THREAD_CPUTIME_ID`). Workloads
`gc-tail-nursery/progs/trusted-load.toit` as in section 1 (every
collection a full one: `-all` modes), modes: `gen` (the C++ generational
collector), `rust` (`rust-inplace-all`: compaction every time), `sweep`
(`rust-sweep-all`, default policy), `sweep-nw` (the waste trigger off).
5 runs each, per run the median over the collections at >= 90 % of the
run's largest live size, then the median over the runs
(`scripts/measure.sh`, `scripts/summarize.awk`, `logs/m-*.txt`,
`logs/summary.txt`). **The machine was saturated** (load average 39-48 on
32 hardware threads during every run, other work, no idle core): each
process was pinned to one CPU (12-15) shared with other load; thread CPU
time removes preemption but not cache and SMT contention: the compacting
collection took 499 ms at 105.6 MB here against 247 ms on an idle core
(section 1.1), about 2x. Compare **ratios within these runs**, not with
section 1's absolute times.

Per collection (thread CPU ms, medians):

| workload | live MB | sweep: trace | sweep | total | proved compaction | C++ old space | sweep / compaction | sweep / C++ | marker's share of a sweep |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| large 8 30 | 6.6 | 8.4 | 2.2 | 10.3 | 19.6 | 7.3 | 0.53 | 1.43 | 81 % |
| large 32 30 | 26.4 | 61.5 | 8.3 | 69.7 | 109 | 52.6 | 0.64 | 1.33 | 88 % |
| large 128 20 | 105.6 | 270 | 33.4 | 306 | 499 | 220 | 0.61 | 1.39 | 88 % |
| mixed 32 40 | 19.4 | 54.9 | 4.3 | 60.6 | 85.7 | 46.5 | 0.71 | 1.30 | 91 % |
| mixed 128 40 | 77.3 | 245 | 15.1 | 263 | 418 | 175 | 0.63 | 1.50 | 93 % |
| hog 3 | 139 | 506 | 32.1 | 535 | 740 | 93.9 | 0.72 | 5.7 | 95 % |

(The compaction: trace 266, places + update + slide 233 at 105.6 MB.)

Per run (medians over 5 runs; "longest" is GCSTATS' longest collection,
wall clock ms and million instructions; GC CPU is the sum of the
collections' thread CPU; pages: GCSTATS' peak):

| workload | mode | sweeps | compactions (waste / other) | waste at end | GC CPU ms | longest ms | longest Minstr | peak pages |
|---|---|---:|---|---:|---:|---:|---:|---:|
| large 8 30 | gen | - | 9 old-space (1 compacting) | - | 16 (old space only) | 10.7 | 36 | 273 |
| | rust | 0 | 91 | - | 1339 | 37.5 | 181 | 265 |
| | sweep | 65 | 7 / 14 | 7.0 % | 728 | 26.8 | 191 | 315 |
| | sweep-nw | 47 | 0 / 14 | 42.9 % | 730 | 31.6 | 97 | 492 |
| large 32 30 | gen | - | 11 (2) | - | 88 | 53.3 | 324 | 1065 |
| | rust | 0 | 55 | - | 2602 | 222 | 970 | 1057 |
| | sweep | 31 | 9 / 12 | 7.8 % | 1715 | 148 | 1025 | 1241 |
| | sweep-nw | 28 | 0 / 12 | 42.1 % | 1369 | 136 | 629 | 1848 |
| large 128 20 | gen | - | 13 (2) | - | 354 | 247 | 1290 | 4097 |
| | rust | 0 | 49 | - | 5592 | 586 | 4341 | 4228 |
| | sweep | 26 | 10 / 11 | 11.3 % | 3993 | 628 | 4555 | 4943 |
| | sweep-nw | 27 | 0 / 11 | 41.8 % | 3134 | 585 | 2808 | 7267 |
| mixed 32 40 | gen | - | 13 (4) | - | 193 | 63.8 | 222 | 1249 |
| | rust | 0 | 55 | - | 2469 | 163 | 735 | 777 |
| | sweep | 35 | 5 / 12 | 2.8 % | 1619 | 140 | 772 | 917 |
| | sweep-nw | 31 | 0 / 12 | 33.5 % | 1384 | 147 | 497 | 1201 |
| mixed 128 40 | gen | - | 13 (4) | - | 453 | 182 | 883 | 4049 |
| | rust | 0 | 45 | - | 4883 | 473 | 3307 | 3097 |
| | sweep | 26 | 6 / 11 | 1.7 % | 3382 | 478 | 3437 | 3491 |
| | sweep-nw | 26 | 0 / 11 | 33.0 % | 2591 | 383 | 2226 | 4642 |

"Other" compactions are the policy's minimum heap size (the heap grows
through 1 MB at the start). "Waste at end" is the median waste of the
sweeps at >= 90 % of the largest live size, as a share of live plus waste.
The small workloads (json 20, richards 20, deltablue 20: heaps of 2-5
pages) compact every time under the policy and match `rust`
(logs/summary.txt); `worker 20` needs a service and does not run in
`trusted-load.toit` (rc 1 in every mode). The "gen" GC CPU counts only
its old-space collections (CPH); its scavenges are in the longest and
instruction columns only, which is why its totals are not comparable
with the `-all` modes' (every collection a full one, the stage-F method).

Reading:

1. **The sweep's real cost**: the sweep phase is 0.31-0.33 ms per MB live
   here (2.2 ms at 6.6 MB, 33 ms at 105.6 MB; about half that on an idle
   core by the 2x factor), 7-19 % of a sweeping collection: about 0.5-0.7x
   the placement it replaces (section 1.1, times 2) and 4-8x the C++ sweep
   per MB (which reads mark words only). As estimated.
2. **Pause reduction**: a sweeping collection takes 0.53-0.72x of the
   proved compacting collection (estimated 0.55-0.6x); against the C++
   old-space collection it is 1.30-1.50x on the large heaps (5.7x on hog,
   whose trace alone is 5.4x the C++ marking).
3. **The marker is the cost**: 81-95 % of a sweeping collection is the
   trace (mark, weak maps, finalizers). Whatever stage S2 gains on marking
   applies to the sweep nearly one for one.
4. **Waste and compactions**: with the trigger (F = 1/8) a compaction
   follows every 2.6-9 sweeps; the waste left is 2-11 % of the kept pages'
   words; peak pages are 13-21 % above compaction every time and from -28
   to +21 % of the C++ collector's. Without the trigger the waste grows to
   33-43 % and peak pages to +47-86 %: the trigger is needed.
5. **Total GC time** (thread CPU): 0.54-0.71x of compaction every time.
6. **The longest pause does not improve**: with the trigger it is a
   compaction (large 128: 628 ms wall, 4555 Minstr, against 586 and 4341
   for compaction every time; 2.5x the C++ collector's longest, 3.5x in
   instructions). Without the trigger it is a sweep of the most wasteful
   heap (0.65x of compaction's in instructions) at the price of 1.7x the
   pages.
7. **Out of memory and the quota**: no regression found: sandbox ctests
   196/196 (quota tests included) in the sweep mode with the minimum off;
   the quota scenario refuses at the same allocation as the compacting
   collector (9.3).

**The gate's verdict** (section 5.3's criteria):

- 1 (sweep cost, pause reduction): met (0.5-0.7x the placement;
  0.53-0.72x the pause).
- 2 (waste accumulation, compactions, peak pages, quota): measured; the
  trigger keeps the waste at 2-11 % with a compaction every 2.6-9 sweeps
  and 13-21 % more peak pages; no quota or out-of-memory regression found.
- 3 (the minor collection's card scan over swept pages): **not measured**
  (the generational glue is not combined with the sweep modes; stage S3).
  Measured since on branch `gc/gen-sweep` (GENSWEEP.md 6.3): the card
  scan of a minor collection costs the same over swept old pages as over
  compacted ones (large 8: 22.8 against 23.0 Mcycles per run, large 128:
  71.0 against 72.9), about 5-10 % of the minor collection's call.
- 4 (the marker's gains): not measured here (stage S2 is being worked on
  separately); the shares above say what is at stake.
- Abandon criterion ("the sweep plus trigger keeps the longest pause above
  1.5x the C++ old-space pause at 32 and 128 MB even with S2's marker"):
  the longest pause is the trigger's compaction, today 2.3x the C++
  old-space collection by thread CPU (499 / 220 ms at 105.6 MB, 109 /
  52.6 at 26.4 MB); halving its trace (the optimistic end of S2; a
  4096-entry stack gave a third, section 1.1) leaves about 1.65x. **So the
  longest-pause target is not reachable with S2 and today's compaction**;
  the remaining gap is the compaction's update and slide (233 ms at 105.6
  MB), not the marker and not the sweep (the criterion assumed the longest
  pause would be a sweep; with the trigger it is not).

**Verdict: GO for S2** (the marker is 81-95 % of a sweep and about half of
a compaction: the one change that helps every collection); **GO for the
sweep as the typical full collection** (pause and total GC time
0.53-0.72x of today's, waste bounded by the trigger); **NO-GO for the
claim that sweeping brings the longest pause within 1.5x of the C++
collector**: that needs S4 (the single-pass compaction) or a policy that
compacts rarely or incrementally, measured again after S2. Measured on a
saturated machine: the ratios are consistent across workloads and runs,
the absolute times about 2x an idle core's. **Superseded by 9.5.1** (the
same gate with the marker of stage S2 merged).

#### 9.5.1 The gate again, with the marker of stage S2 (after the merge)

After merging `wip/collector-proofs` 4a74892cb (host features
`large-mark-stack` and `page-guess`, staticlib `sandbox-gc-host`, which the
host build now selects together with `sandbox-gc-sweep`). Build
`build/msrc/build/host-sweepm2` (a copy of the sources with the
measurement-only patch, so the model-checker runs, which extract from
src/, never saw it: `s1/scripts/sweep-phases-v2.patch`); the patch now
also counts **user instructions** (perf, `GcStats::instructions`) of each
collector call and each C++ old-space collection, which do not depend on
the load. Same workloads, modes, 5 runs, medians at >= 90 % of the largest
live size (`s1/logs/r2/m-*.txt`, `s1/logs/r2/summary.txt`,
`scripts/summarize2.awk`). Load average 27-36 on 32 hardware threads (no
idle core; CPUs 12-15, one stream each).

Per collection (thread CPU ms; million instructions in parentheses):

| workload | live MB | sweep: trace / sweep / total | proved compaction | C++ old space | sweep / compaction | sweep / C++ | marker's share |
|---|---:|---|---:|---:|---:|---:|---:|
| large 8 30 | 6.6 | 4.2 / 1.6 / 5.6 (31.8) | 14.7 (108) | 4.9 (36.2) | 0.38 (0.29) | 1.15 (0.88) | 74 % |
| large 32 30 | 26.4 | 20.3 / 6.9 / 27.3 (128) | 61.8 (431) | 54.4 (324) | 0.44 (0.30) | 0.50 (0.40) | 74 % |
| large 128 20 | 105.6 | 72.7 / 27.8 / 102 (523) | 239 (1730) | 208 (1289) | 0.43 (0.30) | 0.49 (0.41) | 71 % |
| mixed 32 40 | 19.4 | 12.9 / 3.3 / 16.3 (103) | 39.9 (324) | 40.6 (222) | 0.41 (0.32) | 0.40 (0.46) | 79 % |
| mixed 128 40 | 77.3 | 57.9 / 12.6 / 70.3 (456) | 157 (1337) | 151 (882) | 0.45 (0.34) | 0.47 (0.52) | 82 % |
| hog 3 | 139 | 149 / 25.1 / 178 (888) | 333 (2288) | 71.3 (360) | 0.53 (0.39) | 2.5 (2.5) | 84 % |

Per run (medians; GC CPU and GC instructions summed over the run's
collections; "longest": GCSTATS' longest collection, wall ms and million
instructions; peak pages):

| workload | mode | sweeps / waste compactions | GC CPU ms | GC Minstr | longest ms | longest Minstr | peak pages |
|---|---|---|---:|---:|---:|---:|---:|
| large 8 30 | gen | - | 9.8 (old space) | 302 | 5.0 | 36 | 273 |
| | rust | 0 / 0 | 1033 | 7432 | 18.4 | 108 | 265 |
| | sweep | 65 / 7 | 405 | 2509 | 16.7 | 114 | 315 |
| | sweep-nw | 47 / 0 | 299 | 1707 | 12.8 | 42 | 492 |
| large 32 30 | gen | - | 85 | 1477 | 55.8 | 324 | 1065 |
| | rust | 0 / 0 | 1544 | 10827 | 75.7 | 432 | 1057 |
| | sweep | 31 / 9 | 788 | 4357 | 69.6 | 459 | 1241 |
| | sweep-nw | 28 / 0 | 552 | 2556 | 49.3 | 166 | 1848 |
| large 128 20 | gen | - | 325 | 7016 | 210 | 1290 | 4097 |
| | rust | 0 / 0 | 2871 | 20706 | 264 | 1732 | 4228 |
| | sweep | 26 / 10 | 1697 | 10386 | 252 | 1839 | 4943 |
| | sweep-nw | 27 / 0 | 996 | 5435 | 157 | 695 | 7267 |
| mixed 32 40 | gen | - | 154 | 2314 | 41.8 | 222 | 1249 |
| | rust | 0 / 0 | 1204 | 9669 | 45.4 | 325 | 777 |
| | sweep | 35 / 5 | 561 | 3438 | 52.0 | 333 | 917 |
| | sweep-nw | 31 / 0 | 677 | 2653 | 41.9 | 128 | 1201 |
| mixed 128 40 | gen | - | 356 | 6280 | 153 | 883 | 4049 |
| | rust | 0 / 0 | 1827 | 17320 | 165 | 1338 | 3097 |
| | sweep | 26 / 6 | 1205 | 7895 | 214 | 1404 | 3491 |
| | sweep-nw | 26 / 0 | 1160 | 4854 | 157 | 535 | 4642 |

Waste and peak pages are as in 9.5 (the policy and the heap shapes did
not change): the waste at the end 2-11 % with the trigger, 33-43 %
without; at most 16.3 % of a heap's live plus waste bytes after one sweep
(6.6 % on average over 1035 sweeps of heaps above 2 MB). Small heaps
(json, richards, deltablue) compact every time, as `rust`.

Reading:
1. The marker of stage S2 halved the trace (large 128: 270 -> 73 ms
   thread CPU at a lower load; in instructions the whole sweeping
   collection is 523 Minstr); a sweeping collection now costs **0.29-0.39x
   a proved compaction and 0.40-0.52x a C++ old-space collection in
   instructions on the large heaps** (0.88x at 6.6 MB; 2.5x on hog, whose
   marking is still 2.5x the C++'s). The marker is still 71-84 % of a
   sweep.
2. Total GC work: 0.34-0.50x of compaction every time in instructions
   (0.39-0.66x in thread CPU).
3. The longest pause is still a compaction (the trigger's), now 1.0-1.1x
   the compaction-every-time longest, and against the C++ collector's
   longest: **1.42x (large 32 and 128) to 1.59x (mixed 128) in
   instructions, 1.20-1.40x in wall time**; 3.1x at 6.6 MB (a small heap:
   36 Minstr for the C++). Without the trigger (`sweep-nw`) the longest
   pause falls to 0.38-0.40x of compaction's and 0.51-0.61x the C++'s, in
   instructions, at 1.5-1.9x the pages.

*Correction (2026-12-15, TIME.md):* "C++ old-space collection" in
reading 1 and in the verdict below is the C++ COMPACTION at these live
sizes; against a C++ mark-sweep of the same heap the sweep is 0.85-0.93x
in instructions (0.6-1.2x in cycles), not 0.4-0.5x. The longest-pause
comparisons (against the C++ longest, its compaction) stand.


**The gate's verdict, again** (section 5.3; abandon criterion: the
longest pause above 1.5x the C++ old-space pause at 32 and 128 MB with
S2's marker): with S2's marker the longest pause is 1.42x at 26.4 and
105.6 MB live (instructions; 1.20-1.25x wall), 1.50x and 1.59x on the
mixed workloads at 19.4 and 77.3 MB. **GO**: the criterion is met on the
large workloads and missed by a small margin on the mixed ones, where the
remaining gap is the trigger's compaction (update and slide), not the
sweep (the typical sweep is half the C++'s). The typical full collection
is a sweep at 0.4-0.5x the C++ old-space collection's work. Open: S4
(the single-pass compaction) or a policy that compacts rarely for the
longest pause on pointer-rich heaps; criterion 3 (the minor collection
over swept pages, stage S3) still unmeasured.

### 9.6 Device builds unchanged

Evidence in 9.7 (the device staticlib, `gc-sweep/s1/scripts/cmpcode.sh`
against 9dae5dc6b; the loaded sections of the classic-ESP32 firmware with
the options off and with Kconfig TOIT_SANDBOX_RUST_GC, `fw-pair.sh` and
`cmp-loaded.sh`). The new code is under `#ifdef TOIT_SANDBOX_RUST_GC_SWEEP`
(never defined for an embedded build) except one host-only line in
`rust_gc_all_cross_interval_ms`'s `#else` (hosts) branch.

### 9.7 Runs, verdicts and what remains

**After the review round and the merge** (the first run's results below
are kept as they were):
- `verified/gc/check.sh`, all sections: 673 verified in each of gc,
  gc-host, gc32, gc32-host (with and without the host marker features;
  +1 `pguess::guess_page` from the merge, +1 `swbridge::lemma_sw_spec`);
  32 tests per width; no panic paths, sizes unchanged (sweep entry 3476 /
  3228 bytes).
- Sweep-mode tests on the merged host build (staticlib features
  `sandbox-gc-host,sandbox-gc-sweep`): `sweep-test.toit` passes;
  `sweep-refusal-test.toit` passes (object 2026, external 51, stack 6,
  receive 992: the same refusal step as the compacting collector); sandbox
  ctests with `rust-sweep-all`, verify mode, `SWEEP_MIN_KB=0`: 196/196.
- Model checker: the chain `s1/scripts/mc-chain.sh` runs detached, one
  job at a time (log `s1/logs/mc-r3.log`, marker `MC-R3-DONE`, work dir
  `build/acxx-mc3`): the fast sweep entries, then the slow
  `gc-rebuild-sweep/LP64`, `gc-rebuild-sweep-two` (both widths,
  `-two-spare`), the fast compacting entries again (the harness changed),
  then `gc-rebuild-sweep-three`. Each job waits for the shared
  model-checker memory pool (40 GB, held by other work most of the time).
  Done so far: `gc-rebuild-sweep/ILP32` 1627 properties passed (392 s,
  2.9 GB); mutants `-window` (200 s), `-waste` (163 s), `-keep` (239 s),
  `-sentinel` (170 s), `-live` (196 s), `-hard`, `-roots` (158 s) each
  violate exactly their property. Also done in the first, interrupted
  re-run: `gc-rebuild-empty/LP64` (compacting, current harness) 1168
  properties passed. Slow tier: `gc-rebuild-sweep/LP64` 1626 properties
  passed (1312 s, peak 6.1 GB); the two- and three-page jobs follow.
- C++ gates on the final src (after 9533b114e and cc69d2b17):
  `render.sh --check` passes, epoch e9d0cdb2 unchanged, `verified/check.sh
  --only cxx-device,layout-device,counter-access,counter-access-self-test`
  (ACXX_WORK `build/acxx-check3`) all passed. Proof gate `verus, verus32,
  verus-cargo, verus-gc, rlimit-margin, audit` passed after the merge and
  `lemma_sw_spec` (largest gc function still `fin::fin_node` 39.8 %).
- Device builds after the merge: the device staticlib against
  `wip/collector-proofs` 4a74892cb identical after normalization
  (xtensa-esp32, thumbv7m; .text 120845 / 107174); the classic-ESP32
  firmware 4a74892cb against c28846ddc, options off and Kconfig
  TOIT_SANDBOX_RUST_GC: 16 of 17 loaded sections identical in both pairs,
  `.flash.appdesc` differing only in the build-time `git describe`
  (gc28846ddc against gf325b84ca) (`s1/logs/cmpcode-r2.log`,
  `fw-pair-r2.log`).

- **Whole host ctest suite** in the new mode, as `verified/check.sh --only
  rust-gc-all` does it (`RUST_GC_ALL_MODE=rust-sweep-all`, verify mode,
  `-LE flaky`, udp-reuse-port left out) with `TOIT_SANDBOX_GC_SWEEP_MIN_KB=0`
  on `build/host-sweep`: 1259 of 1300 passed in the first run; the 41
  others were tests whose assets the build had not made (toitp, image,
  vessels; `ninja build_test_assets build_test_toitp_requirements
  build_vessel_test_assets`): after building them, `ctest --rerun-failed`
  in the same mode passed all 41. **1300/1300**. 1153 process summaries:
  42335 sweeps; compactions: try-hard 3520, quota 11341, bound 24, waste
  12386 (`s1/logs/full-ctest-sweepall-min0.log`, `full-ctest-rerun.log`,
  `sum-full-min0.txt`).
- **Model checker, fast tier**: `gc-rebuild-sweep/ILP32` 1621 properties
  passed (596 s, 2.9 GB); the six mutants of that run each violate
  exactly their property: `-window` (window), `-waste` (accounting: used
  bytes), `-keep` (pages: the list), `-sentinel` (pages: sentinels),
  `-live` (failure: live words above the tops), `-hard` (policy). The
  seventh, `-roots` (added later, run on its own), violates results: the
  roots (219 s). Before the fix of 7e38e622c the job found
  the live-words defect described in 9.2.
- **Model checker, slow tier** (started detached, see s1.md for the
  marker and the verdicts): `gc-rebuild-sweep/LP64`,
  `gc-rebuild-sweep-two/{LP64,ILP32}`, `gc-rebuild-sweep-three/{LP64,
  ILP32}`, mutant `gc-rebuild-sweep-two-spare/ILP32`. Until they have a
  verdict, S3's "a page of top 0 between kept ones" and the spare-page
  choice are model-checked only by the one-page job's cases (top 0 or not)
  and *tested* (sandbox and host ctests above, verify mode).
- **Model-checker guards**: `mc-pitfall-check.sh` clean;
  `device-mc-check.sh` passes with the new families' device-coverage
  entries ("hosts only").
- **Device builds unchanged**: the device staticlib with the collector
  (`cmpcode.sh` against 9dae5dc6b) disassembles identically after
  normalization for xtensa-esp32-none-elf and thumbv7m-none-eabi (.text
  120845 and 107174 bytes); the classic-ESP32 firmware at 9dae5dc6b and
  7e38e622c (the last commit that touches anything a firmware builds),
  without and with Kconfig TOIT_SANDBOX_RUST_GC: 16 of 17 loaded sections
  identical in both pairs, `.flash.appdesc` differs only in the version
  string (the worktree's `git describe` at build time:
  g7e38e622c-dirty against g196ad951b-dirty).
- **C++ gates after the last src change**: `render.sh --check` and the
  verification epoch (unchanged, e9d0cdb2) pass; `verified/check.sh --only
  cxx-device,layout-device,counter-access,counter-access-self-test` with
  its own `ACXX_WORK`: all four passed (cxx-device 1630 s; the counter
  access check parses `host-rgc-sweep` and finds every access listed).

**What remains** (beyond this stage): the slow-tier verdicts; stage S2
(the marker: the gate's main finding); the longest pause (S4 or a
different compaction policy, measured after S2); S3 (the generational
glue with sweeping full collections, criterion 3 of the gate); a
re-measurement on an idle machine; the independent review of section 6's
text, and only then CONTRACTS.toml and TRUSTED.md.

### 9.8 The independent review and what changed

Report: `opentoit-sandbox-artifacts/trusted-review-sweep/README.md`
(reviewer read-only at b302534eb). It found no reachable quota or safety
violation and confirmed: no allocation below a kept top after the
collection; the C++ heap walkers accept one-word fillers; the pages are
re-sorted at every collection, so E1-E5 hold at the next one; the two
`FATAL` checks never fire (proved). Per finding:

- **F1, F2 (tags cite jobs without verdicts; no LP64 verdict).** The tag
  table of 6.1 now names only jobs with a verdict (9.7 lists them with
  their times); clauses or cases whose jobs have none are tagged
  *reviewed* or *tested* and listed under "not covered". The model-checker
  runs were restarted after the harness and policy changes below (one at
  a time): the fast tier of every `gc-rebuild` entry, then the slow tier's
  `gc-rebuild-sweep/LP64`, `gc-rebuild-sweep-two` (both widths, mutant
  `-two-spare`) and `gc-rebuild-sweep-three`.
- **F3 (scope of other approved texts).** The text is now a separate
  proposed assumption `sandbox_gc_sweep_verdicts` (6.1); the scope changes
  of `sandbox_gc_roots.requires`, the `gc_equiv_trans`, `stack_copy_equiv`
  and `prim_retry` notes, H-GC-R in `heap_quota_rust.cc` (and its evidence
  pointer in docs/sandbox-guarantee.md) and TRUSTED.md section 10's E1 are
  listed with old and new wording (6.2); none is applied on this branch.
- **F4 (policy).** The per-heap claim is now argued by the retry loops'
  try-hard attempt and tested per refusal path
  (`sweep-refusal-test.toit`: object, external allocation, stack growth,
  received message). Across processes: code change (commit 9533b114e) so
  that a heap collected for another process (its process suspended by
  `Scheduler::scan_gc_targets`: cross-process, idle-process, floor
  collections) compacts, and every collection compacts while the system
  heap is below the growth mark; a heap such a collection does not reach
  keeps its last sweep's fillers: stated with its measured bound (6.1).
  Stack slack: stated as a known difference with its bound.
- **F5, F6 (S5).** Reworded: the FREE refunds lower `external_memory_`;
  the waste's lifetime (set by each sweep, zeroed by a compaction,
  unchanged by a skipped collection) and its readers (never the quota or
  the floor); "the pages of the list".
- **F7 (S4).** Reworded: the tail exists only with tail reuse on (default
  off); the limit stated; "nothing allocated below a kept top" after the
  collection moved to "not covered" as *reviewed*.
- **F8 (the bridge read, not checked).** New lemma
  `swbridge::lemma_sw_spec` (commit e59de45f3): the bridge theorem
  applied to `sw_done`, both widths, with and without the host features
  (673 verified); in THEOREMS.txt.
- **F9 (harness precondition).** The previous waste is now assumed within
  the closed bytes plus the allocation page's bytes below its top (the
  real invariant, `new_space_used >= 0`), not within the closed bytes.
- **F10 (wording).** S3 says that `r == 0` stops the VM; S6 says
  "cleared" (verify mode clears and sets them once more) and that the
  collector needs no initial value.
- **F11 (generational exclusion).** In the Scope paragraph, and
  `enable_copying_gc` refuses a heap with both `gen_` and `rust_sweep_`
  (`FATAL`).

### 9.9 The second review and what changed (branch gc/evacuate-e5-review)

The second independent review
(`opentoit-sandbox-artifacts/trusted-review-evacuate/README.md`, findings
A1-A4 for this text; B1-B9 for the evacuation's, EVACUATE.md 9.11):
- **A1 (stale tags).** The slow tier's verdicts of `s1/logs/mc-r3.log`
  (at 668b0345d) are in 6.1's tags: two pages at both widths, three pages
  at ILP32, `-two-spare` at ILP32; `gc-rebuild-sweep-three/LP64` had no
  verdict (out of memory at 12 GB). The harness changed since (the
  evacuation's), so the sweep's slow jobs run again on this branch
  (`gc-evacuate/e5-review`, (b) in 6.1), `three/LP64` with 24 GB.
  "Not covered": more than two pages at LP64, more than three at ILP32.
- **A2 (per-heap claim too strong).** 6.1's policy now says what the
  evacuation's says: refused only right after a compaction of itself,
  holding exactly its live objects; the step may differ by page-tail
  packing; the tests' equal steps are a measurement.
- **A3 (scope list incomplete).** 6.2 items 7-13.
- **A4** (S6's verify-mode double clear: review only): said in S6's tag.
- 9.7's "what remains" for the model checker: done except `three/LP64`.
