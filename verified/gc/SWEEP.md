# A non-compacting full collection for the proved collector (design, stage 1)

Branch `gc/full-nocompact-design` from `wip/collector-proofs` 9897dd143.
Copy: `opentoit-sandbox-artifacts/gc-sweep/README.md`. Measurements, scripts
and the measurement-only patch: `opentoit-sandbox-artifacts/gc-sweep/`.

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
  time stays the policy there.**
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
  point `entry::derive` serves a sweep entry). One amendment PROPOSED for
  the C++ side of the entry: what the glue does with a sweep's results
  (section 6).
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
pub open spec fn sw_done(c, h, st, rptr, rv, nodes, nm, ncb, nn, tused, mk) -> bool {
    exists|hs, nodes2, hw, nodesw, hf, main|
        hide_ok(c, h, hs, nodes, nodes2, ncb) && weak_ok(c, hs, hw, nodes2, nodesw, ncb)
        && heap_ok(c, hs) && heap_ok(c, hw) && heap_ok(c, hf)
        && ip_collected(c, hf, st, rptr, rv, fin_roots(rv, nodesw), tused, c.nf as int)
        && fin_done(c, hw, hf, st, rv, nodesw, nm, ncb, nn, main)
        && (the nodes' keys, lambdas, kinds as given)
        && forall|p| 0 <= p < c.nf ==> swept(c, hf, mk, st.tp, p, st.tus[p])
}
pub fn collect_sw(c, m, rptr, rlen, nptr, ncb, nn, tused, Ghost(h), Ghost(rv), Ghost(nodes),
                  Tracked(st), Tracked(ro), Tracked(mtp), Tracked(mb), Tracked(nm), Tracked(tup)) -> Option<Tracked<Mk>>
    requires collect_ip's preconditions without the line words, and c.smin == usize::MAX,
    ensures  Some(mk) => sw_done(c, h, sw_st(c, h, mk, st.fp, st.rp, tup), rptr, rv, nodes, nm, ncb, nn, tused, mk),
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
- Not proved yet: the sweep's live-word count (an executable sum with a
  bound, its meaning as the sizes' sum: stage S1), an entry
  (`toit_gc_collect_sweep` or a mode of `collect_inplace`), no-panic and
  size of the sweep code on the device targets.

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

No new trusted function: a sweep entry reuses `entry::derive` (its
`entry_ok` is the precondition of `collect_sw` minus nothing it needs, and
`smin` appears in none of its clauses; the entry sets `smin` itself). The
CONTRACTS.toml assumption `sandbox_gc_verdicts` (what the C++ does with the
results) needs an amendment for a sweep:

**PROPOSED: not in force** (to be reviewed by an independent reviewer
before approval; text for TRUSTED.md section 10 and the assumption's note):

> After a sweeping collection (`collect_sw`, entry mode SWEEP), the C++
> (S1) writes every root value back into its slot (the values are
> unchanged; writing them back is harmless); (S2) acts on each node's
> verdict as after a compacting collection; (S3) keeps, in table order,
> exactly the pages whose new top `tused[i]` is non-zero, writes the
> chunk-end sentinel at each kept page's top (checked to be below the
> page's last word), and frees the pages whose top is zero, except that it
> may keep one of them as the empty spare page (a sentinel at its start,
> the allocation top there); (S4) sets the allocation window in the spare
> page or in a new page, never below the top of a kept page; (S5) counts as
> used bytes the live words the sweep returned and as the space the kept
> pages (with the spare); (S6) clears every page's mark bits.

What backs each clause: S1, S2 as today (model-checked jobs `gc-nodes*`,
`gc-rebuild*`); S3-S6 by the `gc-rebuild*` jobs extended with the sweep
mode (any zero and non-zero tops, in any position); S4's "never below a
kept page's top" is what keeps the swept pages tiled and the fillers
unreached (the allocator only bumps above tops), stated in the jobs as "the
allocation window lies in a page without a live object below its start".
The collector-side facts the glue relies on are proved: a page with top 0
holds no marked object, and no word of a marked object changed
(`swept_all`).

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
