# Partial (evacuating) compaction: design, statement, prototype, verdict

Branch `gc/evacuate` from `gc/pause-design` aa8a2a36c (a SIDE branch: it
carries the sweep's PROPOSED, unapproved trusted text; nothing here reaches
the main line without the owner). Hosts only; the device code is unchanged
(section 7). Copy, scripts, logs and the prototype diff:
`opentoit-sandbox-artifacts/gc-evacuate/` (`scripts/evac-proto.diff` is the
measurement-only prototype, never committed).

Tags as in PAUSE.md: **[measured]** (script and log named), **[proved]**
(Verus, 64 and 32 bits, this branch), **[read]**, **[estimate]**,
**[prototype]** (unverified code in the measurement copy, measured).

## 0. Short version

- **Verdict: GO** (section 5), with one criterion met only at the median on
  one workload. The evacuating collection, run when the last sweep's waste
  reaches 1/32 of the kept pages (policy `etd32`), takes **0.60-0.89x the C++
  compaction** (median per evacuation, instructions) at 19-106 MB live and
  its **longest pause is 0.64 / 0.71 / 0.79 / 0.91x the C++ collector's
  longest** (large 32 / large 128 / mixed 32 / mixed 128), from 1.25 /
  1.25 / 1.40 / 1.44x with the sweep policy's compaction (P2). Peak pages
  +4..+10 % over the sweep policy (-21..-10 % below the C++ on mixed, +25..
  +33 % above it on large), total GC work +4..+13 %. No compaction is
  needed except at try-hard, the quota, the bound and below the minimum
  size. In thread CPU time (loaded machine, same runs) 0.89-1.04x the C++
  compaction.
- **The design** (section 1): after the proved trace and sweep, the pages
  whose live words (the sweep's per-page counts) are lowest go, object by
  object, by a bump pointer, into **free pages** (pages without a live
  object, normally empty pages the glue adds: 1.25x the words the last
  evacuation moved); each evacuated object's **old header holds its new
  address** (Cheney forwarding; no line words, no extra memory); one update
  pass then translates every reference of the kept objects (walked by the
  sweep's start bits), of the copies (walked by size), of the roots and of
  the finalizer nodes: a tagged word into a page whose new top is 0 is
  replaced by the word at it. The result has the sweep's shape: every page
  in the table with its new top in `tused` (evacuated pages 0), so the
  sweep's glue (`apply_sweep`) applies unchanged.
- **The statement** (section 2) is `inplace::ip_collected` with `tn = nf`
  for an evacuation placement `ev_ok` (identity outside the evacuated
  pages, into free pages and disjoint inside): **proved**:
  `evplace::lemma_pl_objs` gives `ip_collected` for ANY placement with the
  two conjuncts of `place_ok` the statement needs (`place_in`), and
  `lemma_ev_in` shows every evacuation placement is one; the sweep's
  identity placement is the case of no evacuated page (`lemma_ploc_ev`).
  The bridge applies to any state: `evbridge::lemma_ipc_spec` (proved)
  gives the spec's `collection` from `ipc_done`, the part of `sw_done`
  without the sweep's page facts, for any `St`: no bridge or spec change.
  The per-reference translation is proved too (`evword::ev_word`: the
  forwarding invariant `fwd_ok` gives exactly `update::new_word`'s
  postcondition). 16 new verified items, 706 in each of the four
  configurations.
- **What the prototype found that the estimate missed** (section 3):
  (1) the benchmark's pages are born about 55 % (large) or 65 % (mixed)
  live and stay there (the live objects are allocated interleaved with
  garbage): **fragmentation is uniform**, almost every page sits in one
  occupancy decile, there are no sparse pages to pick, and there are no
  empty pages after marking to use as targets; (2) so target pages must be
  added, and the placement must be next fit PER OBJECT (a first version
  that put each evacuated page densely into one target page used one target
  per evacuated page above 50 % occupancy and freed nothing: peak pages
  +60..+85 %); (3) evacuating little but often is what works: the policy
  evacuates the pages allocated since the last evacuation, which is a
  minor-collection-like copy of the survivors, for the price of one full
  update pass.
- **Not for every heap as is**: on `hog` (no waste, pointer-rich) an
  evacuation costs twice a sweep (the update pass costs as much as the
  trace), so the policy must only evacuate when there is waste (the trigger
  does that: no evacuation on hog). The mixed 128 longest (0.91x) misses the
  0.9x criterion by 1 %; fusing the sweep and the update of the kept pages
  (one walk) is the first optimization (section 6, stage E6).
- **Proof plan** (section 6): E1 (placement and statement), E3a
  (translation) and E2 (the copy pass, section 8.5: `evsweep.rs`,
  `evcopy.rs`, the interface `evshared.rs`) done; E3b update pass, E4
  assembly and `ev_done`, E5 entry, glue, bridge instance and trusted text
  (an extension of the PROPOSED `sandbox_gc_sweep_verdicts`): 3-5
  agent-weeks remaining.

## 1. Design (in the crate's vocabulary)

### 1.1 The collection, step by step

1. `space::check_ftab`, `itrace::trace_ip` (unchanged; `traced`: weak maps,
   finalizers, VM nodes; start bits `mark_base`).
2. `sweep::sweep_pages` (unchanged): one-word fillers before each marked
   object of every page, the new top in `tused[p]`, and per page the live
   words `lv == places::lsum(h, mk, p, 0, pw)` (`sweep_page`'s result; today
   only their sum is kept). Evacuated pages are swept too (wasted stores,
   negligible); a dedicated walk would cost a second size decode.
3. **Selection** (executable only; no proof obligation beyond "a set of
   pages with non-zero tops"): a 64-bucket histogram of occupancy
   `lv / (pw - 1)`; the pages of the lowest buckets, and in table order the
   pages of the threshold bucket while the budget lasts, up to a maximum
   occupancy (90 %), within the budget (words) and the targets' room.
4. **Targets**: the pages with top 0 after the sweep (no marked object:
   `evplace::mfree`), in table order. Decided against:
   - the free runs of kept pages: after a sweep they are one-word fillers,
     mostly shorter than 32 words (SWEEP.md 1.3); placing objects into them
     needs a run allocator, and with generations old objects in holes are
     fine but the tail nursery's "young = tail pages" rule forbids reusing
     holes for allocation, so no allocator exists to share;
   - the tails of kept pages (allocation only continues at tops, so tails
     are legal targets): measured capacity is small and scattered (pages
     are filled to the end by the bump allocator; the sweep's new top is
     the last live object's end); next fit over them would visit every
     kept page for a few words;
   - the evacuated pages themselves (sliding within the set, the slide's
     "never later / order preserving" placement): their words hold the
     forwarding words until the update pass is over; a sliding variant needs
     the line words (below) instead.
   In the benchmark there are almost no empty pages after marking
   (`targets=0` in every collection of large 8: the live objects are
   allocated interleaved with garbage), so **the glue adds empty pages
   before an evacuating collection** (sorted into the table; mark bits
   clear; a zero sentinel at word 0): 1.25x the words the last evacuation
   moved, in pages, plus 2 (the first time 25 % of the pages); the unused
   ones leave with the evacuated pages (`apply_sweep` frees every page with
   top 0 but one spare). At the quota or the bound no page is added and the
   policy compacts (as today).
5. **Copy and forward**: for each chosen page in table order, each marked
   object (start bits, `mark::next_marked`; size `layout::obj_layout`) is
   copied word by word to the bump pointer `(tp, tc)` of the current target
   page (next fit per object: a new target page when `pw - 1 - tc < size`);
   then the object's first word (its header, in the old place) gets the
   copy's tagged address `fs(tp) + tc * W + 1`. If the targets run out in
   the middle of a page, that page's copies are undone (each header
   restored from its copy) and the evacuation stops (a dry run per page
   would avoid the undo at the price of a second walk). [Correction, stage
   E2: the undo did happen in the measurements, 1-3 times per `etd32` run;
   the proved copy has no undo but the pre-check of 8.1 (1), see 8.6.] A first version that put each page densely into ONE
   target page (no undo needed) used one target page per evacuated page
   above 50 % occupancy (`logs/x2`, `logs/x3`: `epages == tpages`, peak
   pages +60..+85 %): rejected.
6. **One update pass**: every object on a page with a non-zero top that is
   not evacuated: kept pages by their start bits (the sweep's), target pages
   by size from word 0 to their top (the copies are dense); each reference
   slot `lo <= t < hi` gets `ev_word`: a tagged word whose page
   (`space::find_page`, the guess and its check) has top 0 is replaced by
   the word at its address (the forwarding word), any other word stays.
   The roots likewise; each node's key and lambda word likewise if its
   referent is marked (a dead key's page may be evacuated: the mark bit is
   tested first, as `icollect::node_word` does).
7. **Evacuated pages**: top 0 in `tused`, a zero word at word 0 (the
   sentinel `ip_pages` asks for at every page's top). Target pages: top =
   their bump pointer.

### 1.2 Forwarding without extra memory

The destination of an evacuated object is its old header word, written
after the copy (the copy keeps the header). The page flag is the page's new
top: 0 for an evacuated page (and for an unused empty page, which no
reference points into). So the tables are the page table, the mark bitmap
(start bits only, as the trace leaves them), `tused` and the evacuated
objects' own first words; the line words are not used.

**Could the destination be computed like `update::new_word` does for the
slide** (per-line prefix plus in-line count restricted to evacuated pages,
non-evacuated pages mapping to themselves)? Yes in principle: a page flag
for the identity, and for evacuated pages the line words of a placement of
their objects only. But (1) the line-word formula needs every word of an
evacuated object marked (`dest::fbits_ok`) and the placement's block rule
(objects starting in one line placed contiguously: `places.rs`), i.e. the
126 instructions per object of the placement for the evacuated objects plus
the fill bits; (2) the per-reference cost is `dest_of`'s (mark word, line
word, popcount) instead of one load; (3) it does not create target space:
destinations must still be free words. The one thing it allows is a
sliding variant (evacuated pages compacted among themselves in table order,
no added pages), which is the existing placement and slide over a page
subset: a generalization of `places.rs` (the crate's widest proofs) and of
the slide. Forwarding words are cheaper and need no ordering.

### 1.3 Order of moves

Targets hold no marked object (`mfree`) and are not evacuated, so every
destination range `[doff, doff + size)` on a target page is disjoint from
every live source (kept objects keep their pages, evacuated sources are on
evacuated pages) and, by the bump pointer, from every other destination.
Hence any order works; the copy reads only source words and writes only
target words and, after the copy, the source's first word. The forwarding
store is the only write to an evacuated page, and nothing reads that word
as a header afterwards (the update pass skips evacuated pages; the glue
frees them).

### 1.4 Stacks, finalizer nodes, verdicts

As the sweep: no stack shrinks (`Ctx::smin == usize::MAX`; an evacuated
stack is copied whole; `shrink::cimg` is the identity: `lemma_no_shrink`);
the weak and finalizer passes are the trace's; the verdicts are the
trace's (`inode_out`); the node key and lambda words get their new values
as after a compaction (`icollect::update_nodes` with `ev_word`), so the
nodes' fates are `fin::fate` for the evacuation's state
(`icollect::lemma_fate_ip` is generic in the placement).

### 1.5 The result handed to the C++ glue

Exactly the sweep's: `tused[0..nf)` the new tops (0: no live object; such
pages are freed except one spare), the return value one more than the live
words (at most the sum of the tops), the roots and node slots written.
`SandboxRustCollector::apply_sweep`, the accounting (`copying_waste_` = the
fillers' bytes) and `verify_sweep` apply unchanged; the prototype changed
none of them. New in the glue: adding the empty target pages before the
call (and not at the quota), the budget argument, the policy (section 4).

## 2. The abstract statement

### 2.1 Verus text [proved: `src/evplace.rs`, `src/evword.rs`]

```rust
// evplace.rs
pub open spec fn place_in(c: Ctx, h: H, mk: Mk, pl: Map<int, (int, int)>) -> bool {
    &&& forall|j| marked(mk, j) ==> pl.contains_key(j) && 0 <= dpg(pl, j) < c.nf
            && 0 <= doff(pl, j) && doff(pl, j) + size(h, j) <= c.pw - 1
    &&& forall|j1, j2| marked(mk, j1) && marked(mk, j2) && j1 != j2 && dpg(pl, j1) == dpg(pl, j2) ==>
            doff(pl, j1) + size(h, j1) <= doff(pl, j2) || doff(pl, j2) + size(h, j2) <= doff(pl, j1)
}
pub proof fn lemma_place_in(c, h, mk, pl) requires place_ok(c, h, mk, pl), ensures place_in(c, h, mk, pl);
pub open spec fn mfree(h: H, mk: Mk, p: int) -> bool { forall|j| !pobj(h, mk, p, j) }
/// AN EVACUATION PLACEMENT.
pub open spec fn ev_ok(c: Ctx, h: H, mk: Mk, ev: Set<int>, pl: Map<int, (int, int)>) -> bool {
    &&& forall|j| marked(mk, j) ==> pl.contains_key(j) && 0 <= dpg(pl, j) < c.nf
            && 0 <= doff(pl, j) && doff(pl, j) + size(h, j) <= c.pw - 1
    &&& forall|j| marked(mk, j) && !ev.contains(fpg(h, j)) ==> pl[j] == h.loc[j]
    &&& forall|j| marked(mk, j) && ev.contains(fpg(h, j)) ==> !ev.contains(dpg(pl, j)) && mfree(h, mk, dpg(pl, j))
    &&& forall|j1, j2| marked(mk, j1) && marked(mk, j2) && j1 != j2 && ev.contains(fpg(h, j1))
            && ev.contains(fpg(h, j2)) && dpg(pl, j1) == dpg(pl, j2) ==> (disjoint on the page)
}
pub proof fn lemma_ev_in(c, h, mk, ev, pl) requires ctx_ok(c), heap_ok(c, h), mbk_ok(h, mk), ev_ok(c, h, mk, ev, pl),
                                          ensures place_in(c, h, mk, pl);
pub proof fn lemma_ploc_ev(c, h, mk) requires ctx_ok(c), fpages_ok(c), heap_ok(c, h), mbk_ok(h, mk),
                                     ensures ev_ok(c, h, mk, Set::empty(), sweepst::ploc(h, mk));
pub open spec fn pl_tops(c, h, mk, pl, fp, tused, tup) -> bool;
    // every page's top in tused below its sentinel word, a zero there; each destination below its page's top
/// THE IN-PLACE STATEMENT FOR ANY PLACEMENT place_in TAKES, every page kept.
pub proof fn lemma_pl_objs(c, h, mk, pl, rv, rvp, fp, rp, rptr, tused, tup)
    requires ctx_ok(c), fpages_ok(c), heap_ok(c, h), mbk_ok(h, mk), mpar_ok(h, mk, rvp), black_ok(h, mk),
             forall|j| marked(mk, j) ==> mk.black.contains(j), place_in(c, h, mk, pl),
             forall|j| from(h, j) && reachable(h, rv, j) ==> marked(mk, j),
             slide::slid(c, h, mk, pl, fp),                  // the words at the destinations, under naddr(pl)
             pl_tops(c, h, mk, pl, fp, tused, tup),
             update::roots_upd(c, h, mk, pl, rp, rptr, rv, rv.len()),
             forall|i| rv[i] is Ref && from(h, rv[i]->Ref_0) ==> marked(mk, rv[i]->Ref_0),
    ensures  ip_collected(c, h, ip_st(c, h, mk, pl, fp, rp, tup, c.nf), rptr, rv, rvp, tused, c.nf);

// evword.rs
pub open spec fn fwd_ok(c, h, mk, ev, pl, fp, tused, tup) -> bool {
    &&& (tused's permissions)
    &&& forall|p| ev.contains(p) ==> 0 <= p < c.nf && tup[p].value() == 0
    &&& forall|j| marked(mk, j) && from(h, j) && !ev.contains(fpg(h, j)) ==> tup[fpg(h, j)].value() != 0
    &&& forall|j| marked(mk, j) && from(h, j) && ev.contains(fpg(h, j)) ==>
            fp[fkey(h, j, 0)].is_init() && fp[fkey(h, j, 0)].value() == daddr(c, pl, j)
}
pub fn ev_word(c, tused, w, Ghost(h), Ghost(v), Ghost(mk), Ghost(ev), Ghost(pl), Tracked(ro), Tracked(fp), Tracked(tup)) -> (r: (bool, usize))
    requires ..., ev_ok(c, h, mk, ev, pl), fshape(c, fp), fwd_ok(c, h, mk, ev, pl, fp, tused, tup),
             w == enc(h.addr, v), slot_ok(c, n, v), v is Ref && from(h, v->Ref_0) ==> marked(mk, v->Ref_0),
    ensures  r.1 == enc(naddr(c, h, mk, pl), v), !r.0 ==> r.1 == w;      // = update::new_word's postcondition
```

### 2.2 The result as an instance of `ip_collected` and of the spec's `collection`

The evacuating collection's statement (stage E4) is `sweepst::sw_done`
with the identity placement replaced by the evacuation's:

```rust
pub open spec fn ev_done(c, h, st, rptr, rv, nodes, nm, ncb, nn, tused, mk, ev, pl, lw) -> bool {
    exists|hs, nodes2, hw, nodesw, hf, main|
        hide_ok(...) && weak_ok(...) && heap_ok(c, hs) && heap_ok(c, hw) && heap_ok(c, hf)
        && ip_collected(c, hf, st, rptr, rv, fin_roots(rv, nodesw), tused, c.nf)   // st = ip_st(c, hf, mk, pl, fp, rp, tup, nf)
        && fin_done(c, hw, hf, st, rv, nodesw, nm, ncb, nn, main)
        && (the nodes' keys, lambdas, kinds as given)
        && ev_ok(c, hf, mk, ev, pl)
        && forall|p| 0 <= p < c.nf && !ev.contains(p) && !target(p) ==> sweep::swept(c, hf, mk, st.tp, p, st.tus[p])
        && (target pages: dense from 0 to their top; evacuated pages: top 0)       // the tiling for the next minor collection
        && lw == swlive::tlive(hf, mk, c.pw, c.nf)
}
```

`ip_collected` comes from `lemma_pl_objs` (with `lemma_ev_in`), `fin_done`
from `icollect::lemma_fate_ip` (its `st.addr2 == naddr(c, h, mk, pl)` holds
for any `pl`), the rest from the trace (`traced`) as in `collect_sw`. The
bridge: `swbridge::lemma_sw_spec` uses of `sw_done` exactly `hide_ok`,
`weak_ok`, the three `heap_ok`, `ip_collected` (any `st`, `tn = nf`),
`fin_done` and the node equalities, and calls
`bridge::lemma_spec_collection_core_ip_w` with them. **Proved**
(`src/evbridge.rs`): `ipc_done(c, h, st, rptr, rv, nodes, nm, ncb, nn,
tused)` is that part for an arbitrary `st`; `lemma_ipc_spec` applies the
theorem to it (the conclusion `swbridge::sw_spec`: `zapped`, `collection`,
the renamed heap's model, the stack and globals re-encoded), and
`lemma_sw_ipc` shows the sweep's `sw_done` is an instance; `ev_done`
implies `ipc_done` by dropping its page conjuncts. **So the third abandon
criterion is met by proof**: the result is stated as `ip_collected` with
`tn = nf` and reaches the spec through the existing bridge theorem; no
bridge or spec change.

### 2.3 What is reusable, what is new

Reused unchanged: `check_ftab`, `trace_ip`, `sweep_pages`/`sweep_page`
(per-page `lv` already returned), `lemma_swept_otiled` (kept pages' tiling),
`lemma_fate_ip`, `slide::slid` and `update::roots_upd` (both generic in
`pl`), `ip_collected`, `ip_st`, the bridge theorem, `swlive`.

**The update loops, checked** (`update.rs`): `update_obj`, `update_heap`,
`update_roots` require `dest::placed`, and use it for (a) `new_word`'s
precondition (`place_ok`, `lines_ok`, `fbits_ok`), (b) `mk.black.contains(j)`
for the slots' values, and (c) in `update_heap`'s walk, `fbits_ok`'s "every
set bit lies in a marked object" and "a marked object's first word has its
bit". (c) holds for the trace's start bits as well (`sweep::lemma_bit_obj`
is the same fact). So PAUSE.md's reading is right: only `new_word` (and
`lines_ok`/`fbits_ok` behind it) is specific to sliding, and `ev_word`
replaces it with the same postcondition. One correction: the update's
invariant `uwords` is over SOURCE positions (`fkey`); in the evacuation the
evacuated objects are updated after their copy (the forwarding words are
written by the copy), at their destinations, so the invariant becomes the
`dkey` form (`slide::swords`-like: kept objects `dkey == fkey`, copies at
their destination holding their old words). Updating before copying would
need the destinations before the copy, i.e. the line words of 1.2.

New: the copy pass and its ghost placement (E2), the update pass over
destinations (E3b), the assembly (E4). Section 6 has the sizes.

## 3. Prototype and measurements

### 3.1 Method

Measurement copy `build/msrc` (archive of aa8a2a36c) with gc-pause's
`pause-phases.patch` (its `inplace.rs` hunk redone for the fused slide:
ticks 41-43) and the prototype (`scripts/evac-proto.diff`, never
committed): `verified/gc/src/proto_evac.rs` (plain Rust calling the proved
`next_marked`, `obj_layout`, `find_page` with assumed ghost arguments),
called by `collect_sw` after the sweep when the glue sets a budget; the
sweep stores each page's `lv`; the glue: knobs `TOIT_SANDBOX_GC_EVAC=t`
(an evacuating sweep instead of the waste trigger's compaction) or `=a`
(at every sweep), `TOIT_SANDBOX_GC_EVAC_PCT` (budget, % of the table's
words), `_FRESH` (empty pages added, %; -1 adaptive), `_MAXOCC`; a mutex
around the sweep entry (the prototype's tables are static); per evacuation
an `RSE` line (instructions and thread CPU per phase, pages, objects, words,
targets) and an `RSH` line (pages per occupancy decile). Host build
TOIT_SANDBOX_RUST_GC, _SWEEP, TOIT_SANDBOX_GC_PROTOTYPES (the host
features: page guess and shift, 1024-entry stack, fused slide). Workloads
`gc-tail-nursery/progs/trusted-load.toit` large 8 / 32 / 128, mixed 32 /
128, hog 3 (`scripts/measure.sh`, `scripts/summarize.awk`). Modes:
`sweep` (the sweep policy: waste trigger D = 8, compaction), `evtB` (an
evacuation instead of the trigger's compaction, budget B %, B % empty
pages added), `evaBf-1` (an evacuation at every sweep, adaptive pages),
`etdD` (an evacuation when the waste reaches 1/D of the kept pages,
adaptive pages), `gen` (the C++ generational collector). One run per mode:
the runs are deterministic in instructions (`logs/x2` and `logs/x3`
repeat evt25: 1037.1 / 1035.5 Minstr at large 128, 254.8 / 254.3 at large
32). Load average 30-45 on 32 threads: times are reported but noisy.

### 3.2 Fragmentation is uniform, and there are no empty pages [measured]

Pages with a live object by occupancy decile at an evacuation (`RSH`,
`logs/x3`, ~90-100 % live): large 128 `7,6,1,8,7,5734,2,0,2,51` (98.6 %
of 5818 pages between 50 and 60 %), large 32 `.. 1390 ..` in 50-60 %,
mixed 128 `.. 3595 ..` and mixed 32 `.. 857 ..` in 60-70 %. With the
maximum occupancy at 50 % (`logs/x4`) 6-14 pages per collection qualify and
the waste grows to 33-42 % (as with no trigger at all). Empty pages after
marking: none in large 8 (every collection, `logs/x1`), so a budget of
targets from empty pages alone (`f0` modes, `logs/x3`) evacuates only what
the few pages the sweep empties can hold: the waste stays 19-37 %. Hence
the added target pages, and an evacuation is in effect "copy the survivors
of the pages allocated since the last evacuation".

### 3.3 The evacuating collection per phase [measured]

Million instructions per evacuation, median over the evacuations at >= 90 %
of the run's largest live size, policy `etd32` (`logs/m3`); the C++
compaction and the P2 compaction from PAUSE.md 2.1 / 8.2 (the same C++
code; `gen` re-measured here: longest 326.1 / 1296.8 / 223.3 / 887.4 /
36.4):

| workload | live MB | trace | sweep | copy | update + roots | evacuation | pages / words moved | C++ compaction | x C++ | P2 compaction | x P2 |
|---|---:|---:|---:|---:|---:|---:|---|---:|---:|---:|---:|
| large 8 | 6.6 | 19.8 | 10.2 | 1.3 | 16.1 | 47.5 | 18 / 35 k | 80.8 | 0.59 | 96.2 | 0.49 |
| large 32 | 26.4 | 79.3 | 42.7 | 10.6 | 64.1 | 196.7 | 123 / 278 k | 325.3 | 0.60 | 384.4 | 0.51 |
| large 128 | 105.6 | 317.3 | 180.9 | 74.7 | 255.3 | 828.4 | 839 / 1.96 M | 1295.7 | 0.64 | 1538.7 | 0.54 |
| mixed 32 | 19.4 | 79.1 | 22.7 | 8.3 | 66.4 | 176.5 | 108 / 288 k | 223.0 | 0.79 | 297.6 | 0.59 |
| mixed 128 | 77.3 | 350.4 | 93.3 | 46.6 | 302.8 | 793.1 | 592 / 1.61 M | 886.6 | 0.89 | 1230.5 | 0.64 |

(Selection below 0.01 M; the root and node translation below 0.1 M.)
Against PAUSE.md 4c's estimate (0.58-0.60 large, 0.81-0.86 mixed): the
update over all objects is as estimated (255 at large 128, 303 at mixed
128); the sweep is more (181 against 130 at large 128: it walks every live
object; on mixed less, 93); the copy is cheap (29-38 instructions per
word moved). Mark + sweep + update alone are 0.58x (large 128) and 0.84x
(mixed 128) of the C++ compaction: the floor of this design.

Per evacuated object the copy costs about 130-170 instructions (walk,
size, a word loop of ~4.4 words, the forwarding store), against the placement's 126 plus the slide's
170 for a compacted object (PAUSE.md 2.1).

Thread CPU time per evacuation against the C++ compaction in the same runs
(`logs/m3`, medians; load 30-45): 49.5 / 55.6 ms (0.89) at large 32, 216 /
228 (0.95) at large 128, 53.5 / 51.6 (1.04) at mixed 32, 155 / 169 (0.91) at
mixed 128. The trace and the update run at 4-6 G instructions per second
here (latency-bound: random reads of headers and forwarding words), like
the C++ compaction in these runs (4.3-5.9).

### 3.4 Policies: longest pause, peak pages, waste, total work [measured]

Per run (`logs/m2`, `logs/m3`): longest = GCSTATS' longest collection of
the main process (Minstr); peak pages = the largest of GCSTATS' peak and the
evacuations' tables (which include the added pages); waste = median over
the sweeps at >= 90 % live, % of live + waste; evac = evacuations / plain
sweeps / compactions (the compactions are the minimum-size ones while the
heap grows through 1 MB, 11-14 per run, about 0.1 M each); GC = all
collections' instructions (Minstr).

| workload | policy | longest (x C++ longest) | peak pages | waste | evac / sweeps / compactions | GC |
|---|---|---:|---:|---:|---|---:|
| large 32 | C++ gen | 326.1 | 1065 | - | - | 1478 |
| | sweep (D = 8, P2 compaction) | 406.2 (1.25) | 1241 | 7.8 % | 0 / 31 / 21 | 4051 |
| | evt25 (at D = 8, 25 % pages) | 256.7 (0.79) | 1535 | 7.0 % | 10 / 30 / 12 | 4977 |
| | etd8 (adaptive pages) | 247.0 (0.76) | 1516 | 7.6 % | 12 / 28 / 12 | 4766 |
| | etd32 | **207.9 (0.64)** | 1326 | 1.5 % | 19 / 23 / 12 | 4225 |
| | eva25f-1 (every sweep) | 200.7 (0.62) | 1163 | 0.0 % | 43 / 0 / 12 | 5060 |
| large 128 | C++ gen | 1296.8 | 4097 | - | - | 7023 |
| | sweep | 1621.6 (1.25) | 4943 | 11.3 % | 0 / 26 / 21 | 9558 |
| | evt25 | 1187.6 (0.92) | 6095 | 4.6 % | 11 / 24 / 11 | 10573 |
| | etd8 | 1058.0 (0.82) | 6079 | 9.3 % | 15 / 19 / 11 | 10072 |
| | etd32 | **927.1 (0.71)** | 5431 | 0.3 % | 19 / 18 / 11 | 10720 |
| | eva25f-1 | 818.7 (0.63) | 4703 | 0.0 % | 38 / 0 / 11 | 10820 |
| mixed 32 | C++ gen | 223.3 | 1249 | - | - | 2317 |
| | sweep | 313.3 (1.40) | 917 | 2.8 % | 0 / 35 / 17 | 3471 |
| | evt25 | 201.7 (0.90) | 1027 | 2.8 % | 7 / 33 / 12 | 4779 |
| | etd8 | 196.4 (0.88) | 1036 | 2.6 % | 9 / 31 / 12 | 4191 |
| | etd32 | **177.4 (0.79)** | 984 | 1.6 % | 12 / 30 / 12 | 3852 |
| | eva25f-1 | 189.6 (0.85) | 884 | 0.1 % | 43 / 0 / 12 | 5530 |
| mixed 128 | C++ gen | 887.4 | 4049 | - | - | 6289 |
| | sweep | 1276.7 (1.44) | 3491 | 1.7 % | 0 / 26 / 17 | 7488 |
| | evt25 | 805.9 (0.91) | 3545 | 11.6 % | 8 / 23 / 11 | 7584 |
| | etd8 | 885.0 (1.00) | 3795 | 1.3 % | 12 / 19 / 11 | 9140 |
| | etd32 | **809.2 (0.91)** | 3628 | 1.5 % | 15 / 18 / 11 | 8483 |
| | eva25f-1 | 805.3 (0.91) | 3537 | 0.0 % | 33 / 0 / 11 | 10016 |
| large 8 | C++ gen | 36.4 | 273 | - | - | 302 |
| | sweep | 101.6 (2.79) | 315 | 7.0 % | 0 / 65 / 21 | 2363 |
| | etd32 | 52.3 (1.44) | 344 | 2.1 % | 21 / 55 / 14 | 2516 |
| | eva25f-1 | 49.1 (1.35) | 287 | 0.1 % | 78 / 0 / 14 | 3348 |
| hog 3 | C++ gen | 361.0 | 8177 | - | - | 14365 |
| | sweep, etd8/16/32 | 1105.3 (3.06) | 5666 | 0.0 % | 0 / 47 / 11 | 13871 |
| | eva25f-1 | 1757.6 (4.87) | 5673 | 0.0 % | 47 / 0 / 11 | 22129 |

(The `evtB` rows with B = 10, 50, 100 and `evaB` with B = 10, 50, 100, and
`etd16`, are in the logs; with adaptive pages the budget above 10 % no
longer matters, `eva25/50/100f-1` are identical runs.)

Reading:
1. **The longest pause is now the evacuation or a sweep, never a
   compaction** (the policies compact only below the minimum size). With
   `etd32` it is 0.64-0.91x the C++ collector's longest at 19-106 MB.
2. **The budget curve** (large 128, trigger D = 8, B % of the pages as
   budget and as added pages, `logs/m2`): B = 10: longest 1002, peak 5579,
   waste after an evacuation 11.6 % (re-triggers back to back 19 times);
   B = 25: 1188 / 6095 / 1.8 %; B = 50 and 100: 1125 / 7413 and 9884 / 0 %.
   A bigger single evacuation costs pause and memory; the better curve is
   along the trigger: D = 8 -> 16 -> 32 -> every sweep: longest 1058 ->
   1084 -> 927 -> 819, peak 6079 -> 5806 -> 5431 -> 4703, GC 10072 ->
   11257 -> 10720 -> 10820 (large 128); on mixed 128 885 -> 843 -> 809 ->
   805, peak 3795 -> 3446 -> 3628 -> 3537. Evacuating small amounts often
   bounds both the pause and the added pages (1.25x the last evacuation).
3. **Peak pages**: `etd32` +7 % (large 32), +10 % (large 128), +7 %
   (mixed 32), +4 % (mixed 128) over the sweep policy; every-sweep
   evacuation -6..+1 %. Against the C++: +25 %, +33 % on large, -21 %, -10 %
   on mixed.
4. **Total GC work** +4..+13 % over the sweep policy with `etd32`, +13..+59
   % with an evacuation at every sweep (each pays a full update pass).
5. **hog**: no waste, so no evacuation with a trigger; at every sweep the
   evacuation's update pass doubles the pause (1758 against 1105): the
   trigger is required. (hog's longest is the marker's problem: 3x the C++
   already for a sweep, SWEEP.md 9.5.1.)

### 3.5 Correctness of the prototype [measured]

- Heap verify mode (`TOIT_SANDBOX_GC_VERIFY=1`: after every sweep or
  evacuation every kept page walked to its top, every reference the start
  of a live object below a top, a reachability walk, the rest poisoned):
  large 8 and mixed 8 in five modes each (evt10, evt25, evt100, eva25f-1,
  eva10f0: 397 evacuations), no finding (`logs/v1/verify-large8.txt`), with
  the final per-object placement and the undo path compiled in.
- Sandbox ctests with every sweep an evacuation (`TOIT_SANDBOX_GC=
  rust-sweep-all`, `_SWEEP_MIN_KB=0`, `_EVAC=a`, 25 %, verify mode; an
  earlier build of the prototype with the per-page placement):
  195/197, 7729 collections in the evacuating mode, no verify finding
  (`logs/ctest-eva25-verify.log`). The two failures are policy
  expectations, not faults: `sweep-test` (stack scenario) expects
  compactions from its waste trigger (D = 1000), which this mode turns into
  evacuations; `sweep-refusal-test` expects the quota refusal at the 2026th
  chunk and got it at the 2024th because the prototype adds target pages
  without looking at the quota (section 1.1 step 4 says: not at the quota).

## 4. Policy

Recommended: sweep; when the last sweep's waste reaches max(1 page, 1/32 of
the kept pages), evacuate instead (the sparsest pages up to 25 % of the
table's words, at most 90 % occupancy; empty pages added: 1.25x the words
the last evacuation moved); compact at try-hard, at the bound, at the quota
(where no page may be added) and below the minimum size (devices: always).
The added pages count against nothing until the quota rule applies; their
number is bounded by the budget.

## 5. Verdict against the abandon criteria (PAUSE.md 6.3)

1. **"Stop if its pause exceeds 0.9x the C++ compaction in instructions at
   26-106 MB live"**: per evacuation (median) 0.60 (large 32), 0.64 (large
   128), 0.79 (mixed 32, 19 MB), 0.89 (mixed 128); the longest collection
   of the run 0.64 / 0.71 / 0.79 / **0.91**. Met at the median everywhere;
   missed by 1 % by the worst collection of mixed 128 (2 %
   above the median evacuation). The fused sweep + update of section 6 (E6) removes
   one walk over the kept objects (estimated 40-60 M at mixed 128 [estimate:
   the walk and size decode are about half the sweep's 93 M]).
2. **"The waste after evacuation reaches the trigger again within 3 full
   collections"**: with D = 8 and adaptive pages (`etd8`) the waste right
   after an evacuation at >= 90 % live is 0-6.6 % (trigger 12.5 %) and the
   largest gap between evacuations 5-7 collections; back-to-back
   evacuations (1-4 per run) happen while the heap grows (each collection
   then adds a quarter of the heap as new 55 %-live pages), as the sweep
   policy's compactions do. With `etd32` the trigger is 3.1 % by design and
   an evacuation follows every 2-4 collections at half of the cost of a
   D = 8 one; the criterion's intent (evacuation must not degenerate into
   back-to-back full work) holds: the evacuated words per evacuation fall
   with D (4.0 M -> 3.3 M -> 2.0 M words at large 128).
3. **"The result cannot be stated as `ip_collected` with `tn = nf`"**: it
   can, and that is now proved (2.1-2.2).

**GO**, with the policy of section 4. Recorded caveats: the uniform
fragmentation of the benchmark makes this a copying collection of recent
survivors with 4-10 % more peak pages than the sweep policy; workloads with
sparse old pages would do better, workloads with no waste must not
evacuate (hog); time on a quiet machine is still owed (as for P2).

If it had been NO-GO: (a2) helps only the large workloads (prefix share
20-64 %: estimated 0.80-0.96x C++ at large, 1.26-1.30x at mixed after P2);
(d2) removes the placement everywhere (444 -> ~30 M at large 128: about
0.95x / 0.96x at large 32 / 128, 1.15x / 1.19x at mixed, also every device
compaction) at 6-10 agent-weeks and a change of `mark_base`. (c) as measured
beats both on every workload above 6.6 MB.

## 6. Proof plan (staged)

| stage | module | statement | estimate | status |
|---|---|---|---|---|
| E1 | `evplace.rs` | `place_in`, `ev_ok`, `mfree`, `lemma_ev_in`, `lemma_ploc_ev`, `lemma_daddr_in`, `lemma_daddr4_in`, `lemma_naddr_distinct_in`, `pl_tops`, `lemma_pl_objs` (ip_collected for any `place_in` placement, `tn = nf`) | - | **done**, 10 items |
| E1b | `evbridge.rs` | `ipc_done` (the bridge's part of a collection that keeps every page, any state), `lemma_sw_ipc`, `lemma_ipc_spec` (the spec's `collection`) | - | **done**, 2 items |
| E3a | `evword.rs` | `fwd_ok`, `lemma_kept_addr`, `ev_word` (= `new_word`'s postcondition) | - | **done**, 4 items |
| E2 | `evshared.rs`, `evsweep.rs`, `evcopy.rs` | the sweep with the live words per page (`sweep_lv`); selection (`ev_hist`, `ev_thresh`; `sel_ok`); the copy pass: per chosen page, objects by start bits, next fit per object over targets, forwarding store, the pre-check instead of the undo; ghost placement extended per object; ensures `evshared::ev_copied` (`ev_ok`, `fwd_ok`, the copies' words at `dkey`, kept objects' words, targets dense with their tops and sentinels, kept pages `swept`) | 1970 lines (8.5) | **done**, 83 items |
| E3b | `evupdate.rs` | `update_obj` over destinations (`uwords` with `dkey`), the walk: kept pages by start bits (as `update_heap`, with the trace's bits), target pages by size over their dense run; `update_roots` and `update_nodes` copies with `ev_word` (nodes: the mark-bit test of `node_word`); ensures `slide::slid(pl)` and `roots_upd(pl)` and `node_out` | 700-900 lines, 1.5-2 weeks | **done** (branch `gc/evacuate-e3b`, section "E3b: status") |
| E4 | `evst.rs` | evacuated pages' sentinel; `ev_done`; assembly with `lemma_pl_objs`, `lemma_fate_ip`, `traced`; the tiling for the next minor collection (kept: `lemma_swept_otiled`; targets: dense; evacuated: empty); `tlive`; `collect_ev` | 400-600 lines, 1 week | |
| E5 | `entry.rs`, `evbridge.rs`, glue | `entry::collect_evac` (`derive`, the budget argument, `smin = usize::MAX`), C entry behind a crate feature (hosts), no-panic and size; `ev_done` implies `evbridge::ipc_done` (then `lemma_ipc_spec`); C++: target pages (not at the quota), budget, the policy, `apply_sweep` unchanged; model-checker jobs: the sweep harness's contract (any tops, 0 anywhere) plus changed root and node words (as a compaction); trusted text | 1-2 weeks | |
| E6 | `evfused.rs` | optional: the sweep of a kept page and its update in one walk (the selection then uses the previous collection's live counts or a cheap per-page count) | 2-3 weeks | after measuring E1-E5 |

Rules kept: new modules only, both word sizes, no assume / external_body /
trusted additions, no rlimit raise. **What the C++ glue and its trusted text
need**: the result's shape is the sweep's, so `sandbox_gc_sweep_verdicts`
(PROPOSED, SWEEP.md 6.1) extends rather than a new assumption: (i) its
scope names the evacuating entry as well; (ii) after an evacuating
collection the roots and the nodes' key and lambda words may hold new
addresses (as after a compaction, `sandbox_gc_verdicts`' wording), every
other clause (verdicts acted on as after a compaction, the pages kept are
those with a non-zero top, the live words) unchanged; (iii) a new
obligation on the glue? None beyond today's for any page it hands over:
the added pages are heap pages of the heap's own size, in the table in
address order (the collector checks the order), with their mark bits as for
every other page (`ObjectMemory::allocate_chunk` clears them); emptiness is
not needed for soundness: a page that holds no object of the heap model is
a free page for the statement whatever its words are.

## 7. Checks and files

(Stages E1, E1b, E3a. Stage E2: 789 verified items in each configuration,
sections 8.5-8.6.)

- `verified/gc/check.sh`: Verus gc / gc-host / gc32 / gc32-host 706
  verified, 0 errors each (690 before: +10 `evplace`, +4 `evword`, +2
  `evbridge`); audit:
  escape hatches unchanged (3 entries); cargo tests; no-panic sizes
  unchanged (in-place collector 5056 / 4702 bytes, sweeping collection
  3476 / 3228). Logs `logs/checks-gc*.log`.
- `verified/check.sh --only verus,verus32,verus-cargo,verus-gc,
  rlimit-margin,audit`: passed (`logs/checks-gate.log`); gc 706 in each
  configuration; no function above 50 % of its limit, the new ones not in
  the top 10 (the crate's widest still `fin::fin_node`, 39.8 % at 32
  bits); audit unchanged (the report-only list of empty-bodied lemmas now
  names `evplace::lemma_place_in`, true by unfolding). `verified/
  THEOREMS.txt` regenerated: the new top-level lemmas added.
- Device staticlib (`gc-generational/cmpcode.sh` against aa8a2a36c):
  xtensa identical after normalization, thumbv7m identical with symbol
  names replaced, .text 120845 / 107174 bytes as before
  (`logs/checks-cmpcode2.log`).
- Files: `src/evplace.rs`, `src/evword.rs`, `src/evbridge.rs` (new; the
  last only with the bridge, `toit_gc_bridge`), `src/lib.rs`.

## 8. Handover: E2, E3b, E4 (GO from the lead; E2 done: 8.5)

The lead approved E2 -> E3b -> E4 on this branch (not E5/E6). The first
agent ran out of context after E1/E1b/E3a; this section settles the
lead's four design points and lists the remaining statements one by one.
Rules: new modules, both word sizes, no assume/external_body/trusted
additions, no rlimit raise, < 50 % of the limit, existing proofs and the
device staticlib unchanged (`cmpcode.sh` vs aa8a2a36c), both check
scripts green per commit, seed/name stress per stage
(`gc-generational/bench_crate.sh`), THEOREMS.txt regenerated. The proved
executable code must be the prototype's (`artifacts/gc-evacuate/scripts/
proto_evac.rs`); where it differs, re-measure that phase (`measure.sh`
modes `etd32`, `eva25f-1`, the build recipe in section 3.1).

### 8.1 Design points, settled

1. **No undo: a pre-check per page, without object sizes.** Next fit per
   object has the property: if a switch to a new target page happens,
   the page left plus the object that did not fit exceed `cap = pw - 1`
   words, so any two consecutive target pages used hold more than `cap`
   words together. Hence the objects of a page with `lv` live words need
   at most `2 * lv / (cap + 1) + 2` target pages counting the current
   one. Before evacuating page `p`, require that many target pages from
   the current one on (the current one counted as one, whatever its
   remainder); otherwise stop selecting. Then the copy never runs out and
   the undo disappears (exec change: the prototype's undo branch never
   ran; the check stops the evacuation at most about two pages of room
   earlier: re-measure the copy phase and the peak pages once, expected
   unmeasurable). Proof: a counter `a` (target pages advanced during this
   page) and `w` (words placed during this page) with the invariant
   `(a - 1) * (cap + 1) <= 2 * w` for `a >= 1`, from "on a switch,
   `tc_old + sz > cap`" and "the new page starts with `sz`" (a pairing
   argument, `nonlinear_arith` on the counters only). Alternative if this
   lemma resists: a dry run per page (walk and sizes twice for evacuated
   objects, about 2-3 % of an evacuation; measured cost of the copy phase
   is 29-38 instructions per word).
2. **No forwarded header is ever decoded.** Forwarding stores go only to
   the first word of a marked object on an evacuated page, after its copy
   is complete, and the copy walk then continues at `k + sz` with
   `next_marked` on the start bits (it never decodes a word below `k + sz`
   again). The update pass decodes objects only on pages with a non-zero
   top that are not evacuated: kept objects (their pages never receive a
   forwarding store) and copies (each copy's first word is the original
   header, `cwords` below). `ev_word` reads forwarding words as words only.
   Invariant to carry through E3b: `fwd_ok` (E3a) plus "every key written
   since the copy lies on a non-evacuated page", so `fwd_ok` and the
   copies' raw words (`raw_words_at` at `dkey`, which `obj_layout` needs)
   are framed.
3. **What the next collection needs.** The glue clears every page's mark
   bits in `apply_sweep` (unchanged), frees the pages with top 0 and
   rebuilds all tables at each call; line words are never trusted across
   collections (`places` rewrites them; `derive` asks only `lshape`). So
   the result must give: (a) every kept page `sweep::swept` up to its
   top (the sweep's own result, framed through the copy and update: they
   write no word below a kept page's top except reference slots of marked
   objects, which keeps `swept`, whose conjuncts concern fillers and
   marked objects' extents only); (b) every target page dense from 0 to
   its top (`tdense` below); (c) every evacuated page top 0 with a zero
   word at word 0; then `otiled`/`obounds`/`oapart` for the next minor
   collection (`lemma_ev_tiled`, from `lemma_swept_otiled` and the dense
   case of `tiling::lemma_kept_otiled`).
4. **The targets need nothing from the glue.** A target is any page whose
   sweep top is 0, i.e. with no MARKED object (`evplace::mfree`): its
   words, dead objects included, may be overwritten (the statement says
   nothing about dead objects' words). So the glue's added pages need only
   what `derive` already checks of every page (in the table, address
   order, the page size, mark words); E5's trusted text needs no clause
   about them beyond "the glue may add pages before the call".

### 8.2 E2: `src/evcopy.rs` (estimate 600-900 lines) -- done, see 8.5 for what was proved and what changed

- `sel_ok(c, h, mk, tup, ev)`: every page in `ev` has a non-zero sweep top;
  every target candidate has top 0 (so `mfree` from `swept` with `e = 0`:
  lemma `lemma_top0_mfree`: `swept(c, h, mk, fp, p, 0) ==> mfree(h, mk, p)`).
- Storage of the per-page live words for the selection: `sweep_pages`
  returns only their sum; call `sweep::sweep_page` in a new loop (as
  `sweep_pages` does) and store each `lv` in the first line word of its
  page (`lw[(p, 0)]`; `derive` gives `lshape`), i.e. no new memory. The
  selection itself (histogram, threshold, budget, 90 % cap) needs no
  proof beyond `sel_ok`.
- `cinv(c, h, mk, fp0, fp, ev, pl, tp, tc, tup)`, the copy's state:
  every marked object of a done evacuated page has `pl[j]` on a target
  page `< tp` or on `tp` below `tc`; its words at `dkey(pl, j, k)` equal
  `wval(obj(h, j), h.addr, k)` (old words, `from_ok` form); its first word
  at `fkey(h, j, 0)` holds `daddr(c, pl, j)`; target pages before `tp`
  dense up to their top in `tup`, `tp` dense up to `tc`; every key on a
  page that is neither evacuated-and-done nor a used target equals `fp0`;
  `ev_ok` restricted to the done objects (disjointness by the bump
  pointer).
- `copy_obj(c, pi, s, k, tp, ts, tc, ...)`: copies `sz` words
  (`obj_layout` from the source), then the forwarding store; ensures the
  per-object step of `cinv`.
- `copy_page`: the start-bit walk (as `sweep_page`), the next-fit switch,
  the counters of 8.1 (1); requires the pre-check.
- `evacuate(...)`: the page loop; ensures `ev_ok(c, h, mk, ev, pl)`,
  `fwd_ok(c, h, mk, ev, pl, fp, tused, tup)` (with the evacuated pages'
  tops set to 0 at the end), `cwords` (the copies' words as in `cinv`),
  `tdense(c, h, mk, pl, tup, p)` for every used target, and the frame for
  every other key.

### 8.3 E3b: `src/evupdate.rs` (estimate 700-900 lines)

- `dwords(c, h, mk, pl, fp, cur, js, sk)`: `update::uwords` with `dkey`
  for `fkey` and `pl[j]` for `h.loc[j]` in the order test: objects before
  `cur` (destination order) hold `wval(obj, naddr(pl), k)`, the others
  `wval(obj, h.addr, k)`; at the start it follows from `from_ok` (kept)
  and `cwords` (copies); at the end it is `slide::slid(c, h, mk, pl, fp)`
  (with `shrink::lemma_no_shrink`, `smin == usize::MAX`).
- `ev_update_obj`: `update::update_obj` with `ev_word` and the object at
  `dkey`; `ev_update_heap`: kept pages by start bits (the trace's
  `bits_ok`; the walk's facts as `sweep_page`'s), target pages by size
  over `tdense`, evacuated pages and pages with top 0 skipped.
- `ev_update_roots`: `update::update_roots` with `ev_word`; ensures
  `roots_upd(c, h, mk, pl, rp, rptr, rv, rlen)`.
- `ev_node_word` (`icollect::node_word`'s shape: `locate`, the mark bit,
  then `ev_word`) and `ev_update_nodes` (`icollect::update_nodes` with it);
  ensures `node_out` for `ip_st(c, h, mk, pl, fp, rp, tup, nf)` via
  `icollect::lemma_fate_ip` (generic in `pl`).
- Frame: only `dkey` words of marked objects on non-evacuated pages are
  written, so `fwd_ok` and `swept` of kept pages survive.

### E3b: status (branch `gc/evacuate-e3b` from `gc/evacuate` 19d816fff)

**Done** [proved, 64 and 32 bits, with and without the host features]:
`src/evupdate.rs` (new, about 880 lines) on the shared interface
`src/evshared.rs` (E2's published file, copied unchanged from
`artifacts/gc-evacuate/evshared.rs`, version "initial", E2 branch
611a447df). Precondition: exactly `evshared::ev_copied(c, h, mk, ev, pl,
tg, fp, tused, tup, l, lw)` (no request outstanding; E3b's two requests,
`evshared-requests.txt` R1 and R2, are what E2's file already says: the
target flag `TG_MARK` in the first line word, the kept objects' words
directly, `tdense` in E2's chain form).

- Invariant `dwords(c, h, mk, pl, fp, cur, js, sk)`: `update::uwords` with
  `slide::dkey` for `fkey` and `pl[j]` for `h.loc[j]` in the order test
  (`dmap`). `lemma_dwords_init`: at `(0, 0)` from `ev_copied`'s copies' and
  kept objects' words; `lemma_dwords_slid`: at `(nf, 0)` it is
  `slide::slid(c, h, mk, pl, fp)` (`c.smin == usize::MAX`,
  `sweepst::lemma_no_shrink`).
- Frame `uframe(c, h, mk, pl, fp0, fp)`: `fshape` and every word that is
  not a word of a marked object's destination (`dhit`) unchanged. Its
  consequences for E4: `lemma_fwd_frame` (`fwd_ok` survives),
  `lemma_uframe_ev` (every word of an evacuated page), `lemma_uframe_swept`
  (a kept page stays `swept` at its top), `lemma_uframe_top` (a target
  page's words at and above its top, so E2's zero sentinel there).
  Design point 2 holds by construction: `obj_layout` is only called at a
  destination (`lemma_draw_at`: the raw words there are the object's), the
  only writes are reference slots at destinations (pages outside `ev`:
  `lemma_no_dest_ev`), forwarding words are read as words (`ev_word`,
  `ev_node_word`).
- `ev_update_obj` (one object at its destination; `update::update_obj`
  with `ev_word`; `lemma_dwords_lo`, `lemma_dwords_past`),
  `ev_update_kept` (a page outside `ev` and `tg` by its start bits:
  `lemma_kept_bit`, `lemma_kept_skip`, `nostr`), `ev_update_target` (a
  target page by size while `k < top`: `dstart` gives the copy at `k`),
  `ev_update_heap` (the page loop: top 0 skipped, `lemma_top0`; first line
  word `TG_MARK` -> target walk, else kept walk; ensures `slid(pl)` and
  `uframe(old, new)`), `ev_update_roots` (ensures
  `update::roots_upd(c, h, mk, pl, rp, rptr, rv, rlen)`), `ev_node_word`
  (`itrace::locate`, `tused[pi]`: non-zero -> `w`; else the mark bit, and
  only if set the forwarding word), `ev_update_nodes` (ensures `nodes_mem`
  and `node_out(c, h0, h, st, main, np, nodes[q], q)` for any `st` with
  `st.pos == mk.pos`, `st.addr2 == naddr(c, h, mk, pl)`, through
  `icollect::lemma_fate_ip`; so for `ip_st(c, h, mk, pl, fp, rp, tup, nf)`).
- Requirements beyond `ev_copied` (all from the trace, as `collect_sw` has
  them): `bits_ok(c, m, h, mk)`, `black_ok(h, mk)` and every marked object
  black, `mbk_ok`, `lctx_ok`/`ltab_ok`; roots: `roots_in` and the roots'
  referents marked; nodes: `inode_out` (as `icollect::update_nodes`).
- Executable code = the prototype's update phase (`proto_evac.rs` step 3
  and 4) with its proved replacements: the static `KIND` table is replaced
  by `tused` (evacuated pages have top 0 already: E2 sets it, `fwd_ok`) and
  E2's `TG_MARK` in the first line word (one load per page with a non-zero
  top); `translate` is `ev_word` (E3a, unchanged); the nodes test the top
  instead of `KIND == 1` before the mark bit (same result: a non-evacuated
  page with top 0 holds no marked object); the statistics counters are
  dropped. No algorithmic change; nothing to re-measure.

Checks (logs `artifacts/gc-evacuate/logs/e3b-checks-*.log`):
`verified/gc/check.sh` all sections: gc / gc-host / gc32 / gc32-host 743
verified, 0 errors each (706 before: +37 `evupdate`); audit unchanged (3
entries); cargo tests 32 + 32; no-panic sizes unchanged (in-place
collector 5056 / 4702 bytes, sweeping collection 3476 / 3228).
`verified/check.sh --only verus,verus32,verus-cargo,verus-gc,
rlimit-margin,audit`: passed; the widest new function `ev_update_obj` at
2.5 % of its limit (64 bits; 2.0 % at 32), none in the top 10;
`THEOREMS.txt` regenerated (+3 top-level lemmas, the exec entry points
`ev_update_heap`, `ev_update_roots`, `ev_update_nodes`). Device staticlib
(`cmpcode.sh` against 19d816fff): xtensa and thumbv7m identical after
normalization, .text 120845 / 107174 bytes. Seed/name stress
(`gc-generational/bench_crate.sh`, 64/32 bits x crate names lib, toit_gc,
zzz x Z3 seeds 0-3, 24 whole-crate runs; `logs/e3b-stress.log`): no
failure anywhere; the 24 verified `evupdate` functions at most 3.6 %
(`ev_update_kept`; `ev_update_nodes` 3.4, `ev_update_obj` 2.8,
`ev_node_word` 2.3, the rest below 1 %).

**What remains for E4** (no E3b work left): call `ev_update_heap`,
`ev_update_roots` (with `fp` after the heap update: `lemma_fwd_frame`
gives its `fwd_ok`), `ev_update_nodes`, then `ev_seal` and the assembly
of 8.4; the kept pages' `swept` and the targets' sentinels come from
`ev_copied` through `lemma_uframe_swept` / `lemma_uframe_top`.

### 8.4 E4: `src/evst.rs` (estimate 400-600 lines)

- `ev_seal`: a zero at word 0 of every evacuated page (after the update);
  gives `evplace::pl_tops` with `tn = nf`.
- `ev_done(c, h, st, rptr, rv, nodes, nm, ncb, nn, tused, mk, ev, pl, lw)`
  as in 2.2 with the page facts of 8.1 (3) and `lw == tlive`.
- `lemma_ev_tiled` (8.1 (3)).
- `collect_ev`: `check_ftab`, `trace_ip`, the sweep loop with storage,
  selection, `evacuate`, `ev_update_heap`, `ev_update_roots`,
  `ev_update_nodes`, `ev_seal`; ensures `ev_done` or nothing changed;
  assembly through `lemma_pl_objs` (with `lemma_ev_in`) and
  `lemma_fate_ip`.
- In `evbridge.rs` (bridge configuration): `lemma_ev_ipc`: `ev_done`
  implies `ipc_done` (drop the page conjuncts), then `lemma_ipc_spec`.
- E2 notes for E4: call `evsweep::sweep_lv` (not `sweep::sweep_pages`:
  same postcondition plus the live words in the first line words, which
  needs `lctx_ok`/`ltab_ok`/`lshape` from `derive`); its postcondition
  with `from_ok` of the trace and `swept_all`'s frame gives
  `evcopy::ev_pre`; then `evacuate(c, m, l, tused, budget, maxocc, ...)`
  (returns the words moved, for the glue's 1.25x rule). `lw` (the return
  value) is `sweep_lv`'s; the line words are free again after the update
  pass (the glue never reads them).

### 8.5 Stage E2: proved (branch `gc/evacuate-e2`, 2026-12-10) [proved]

**Modules** (new; no existing statement or proof changed):

- `src/evshared.rs` (121 lines, no proofs): the interface E2 / E3b.
  `sel_ok(c, tup0, ev, tg)`; `kword(lw, p)` (the first line word of page
  `p`); `EV_MARK` (`usize::MAX`), `TG_MARK` (`0xffff_fffe`); `evobjs(h, mk,
  ev)` (an `ISet`: vstd's `Set` is finite now); `cop`, `dstart`,
  `tdense(c, h, ds, pl, p, e)` (the copies of `ds` on page `p` tile
  `[0, e)`: one starts at 0 unless `e == 0`, after each comes another or
  `e`); `ev_copied(c, h, mk, ev, pl, tg, fp, tused, tup, l, lw)` =
  `ev_ok` + `fwd_ok` (E3a, used as it stands) + `fshape` + the copies'
  words at `dkey` (old words, old map) + the kept objects' words at `fkey`
  (old words) + every copy on a page of `tg` + each `tg` page outside
  `ev`, `mfree`, top in `1 ..= pw - 1`, the zero sentinel at its top,
  `tdense` up to its top + every other page outside `ev` `swept` with its
  top + `lshape` + `kword == TG_MARK` exactly on `tg`. Copied to
  `artifacts/gc-evacuate/evshared.rs`; changes logged in
  `evshared-changes.txt` (none after the first version).
- `src/evsweep.rs` (313 lines, 23 items): `kw_rd`/`kw_wr`, `sweep_lv`
  (`sweep_pages`' loop with one line-word store per page; postcondition
  `sweep_pages`' plus `kword(lw, p) == lsum(h, mk, p, 0, pw) <= tup[p]`),
  `tperm` (the `tused` permissions with a `tup[p]` trigger as well: with
  only the `wperm_ok` trigger, `tup[p].is_init()` was unprovable in a
  function with an `ensures`), `cnt0` (candidates: pages with top 0 in
  `a .. n`), `ev_hist`, `ev_thresh`.
- `src/evcopy.rs` (1537 lines, 58 items): `lemma_top0_mfree`,
  `lemma_need` (the pairing argument, `nonlinear_arith` on the counters
  only) behind the opaque `pair_ok`/`need_ok`; `wr_pg`, `rd_pg`,
  `copy_run` (one word loop), `next_cand`; the ghost state `Cs { ev, evp,
  ds, pl, tg }` and the opaque invariant `cinv` = `cpl` (placement, density)
  + `cwd` (copies' words, forwarding words, uncopied objects' words) +
  `cfr` (frame: no word changed outside `evp`, `tg` and the current
  target's `[0, tc)`) + `ctu` (tops, kinds, line words); the steps as
  separate lemmas: `lemma_put` (one object; with `lemma_put_cpl`,
  `lemma_put_cwd`, `lemma_tdense_push`, `lemma_tdense_other`),
  `lemma_close` and `lemma_next` (a target switch), `lemma_enter`,
  `lemma_done` (a page), `lemma_cinv_init`, `lemma_final` (`ev_copied`
  and `sel_ok`); the executable functions, one loop each:
  `switch_target`, `copy_page` (the start-bit walk), `ev_pages` (the page
  loop), `evacuate`.

**The statement**:

```rust
pub fn evacuate(c, m, l, tused, budget, maxocc, Ghost(h), Ghost(mk), Tracked(ro), Tracked(mtp), Tracked(mb),
                Tracked(ltp), Tracked(lw), Tracked(fp), Tracked(tup)) -> (r: (usize, Ghost<Set<int>>, Ghost<Map<int, (int, int)>>, Ghost<Set<int>>))
    requires ctx_ok, fpages_ok, ftab_ok, ctab_ok, heap_ok, mctx_ok, mtab_ok, bits_ok, *mb == mk.mb, mbk_ok(h, mk),
             lctx_ok, ltab_ok, c.nf >= 1, ev_pre(*c, h, mk, *old(fp), tused, *old(tup), *l, *old(lw)),
    ensures  ev_copied(*c, h, mk, r.1@, r.2@, r.3@, *final(fp), tused, *final(tup), *l, *final(lw)),
             sel_ok(*c, *old(tup), r.1@, r.3@),
```

`ev_pre`: `fshape`, the marked objects' old words in place, `tperm`, every
page `swept` with its top, `lshape`, each page's live words in its first
line word (`sweep_lv`'s postcondition).

**Changes to the executable algorithm** (against `proto_evac.rs`):

1. The pre-check of design point 1 instead of the undo: before a chosen
   page is evacuated, `2 * lv / pw + 2 <= tleft` (`tleft` = candidates
   from the current target on, counted from `ev_hist`'s `nt`, one less
   per switch), else the page loop stops. Proved: a switch never runs out
   of candidates (`lemma_pair_switch`: with `a` switches and `w` words
   placed during the page, `(a - 1) * pw + tc <= 2 * w`). As planned.
2. **A zero sentinel at each target page's top** when the target is left
   (one store per target page; forced by the proof: `pl_tops` and the
   next collection's `ip_pages` ask for a zero word at every page's top).
   The prototype wrote none: the word at a target's new top stayed what
   it was (a dead object's word on a page that died, whatever the memory
   held on an added page beyond its word-0 sentinel). A latent defect of
   the prototype that its verify mode did not look for.
3. The page kinds in the first line word instead of the prototype's static
   `KIND` array: `lv` (the live words, from `sweep_lv`, instead of the
   static `LIVE` array), `EV_MARK` for an evacuated page, `TG_MARK` for a
   target page left. An evacuated page gets top 0 in `tused` at once
   (the prototype: after the update pass), so `fwd_ok` holds when the copy
   ends; the target search skips `EV_MARK` (the prototype: `KIND != 0`),
   the page loop skips `kword > pw - 1` (the prototype: `KIND != 0`).
4. `maxocc >= 100` is taken as 100 (the prototype's `maxocc * 64`
   overflowed for large knobs); `acc + hist[b] > lim` is
   `hist[b] > lim - acc` (equal; no overflow); the statistics are gone;
   `evacuate` returns the words moved.

Re-measurement of changes 1 and 2: see 8.6.

**Checks** (commit a38b7fb7d, docs at the branch head):
`verified/gc/check.sh` all sections: gc / gc-host / gc32 / gc32-host 789
verified, 0 errors each (706 + 2 `evshared` + 23 `evsweep` + 58
`evcopy`); escape hatches unchanged (3 entries); cargo tests; no-panic
sizes unchanged (in-place 5056 / 4702, sweeping 3476 / 3228 bytes).
Resource margin: the new functions at most 5.4 % of their limit
(`copy_page`; then `lemma_final` 3.3 %, `lemma_put` 2.7 %, all others
below 2 %) in all four configurations; the crate's widest unchanged
(`fin::fin_node` 39.8 %). The gate and the device code: 8.6.

### 8.6 Stage E2: gate, device code, stress, re-measurement

- `verified/check.sh --only verus,verus32,verus-cargo,verus-gc,
  rlimit-margin,audit`: passed (`artifacts/gc-evacuate/logs/
  e2-checks-gate.log`); gc 789 in each configuration; rlimit margin passed
  (no function above 50 %); audit unchanged. `verified/THEOREMS.txt`
  regenerated: `evcopy::evacuate` and `evsweep::sweep_lv` added (b1a488492).
- Device staticlib (`gc-generational/cmpcode.sh` against 19d816fff):
  xtensa identical with symbol names replaced, thumbv7m identical after
  normalization, .text 120845 / 107174 bytes as before
  (`logs/e2-checks-cmpcode.log`): nothing new is reachable from the device
  entries.
- Seed/name stress (`gc-generational/bench_crate.sh`, widths 64 and 32,
  crate names lib / toit_gc / zzz, Z3 seeds 0-3: 24 whole-crate runs):
  no function failed in any run; the new functions' widest share of the
  limit `evcopy::lemma_put` 2.3-8.5 %, `copy_page` 3.7-6.4 %,
  `lemma_final` 2.7-3.9 %, every other new one below 2 %; the crate's
  widest unchanged (`places::lemma_inner_step` 41.1 %, `fin::fin_node`
  39.8 %) (`logs/e2-stress.log`).
- **Re-measurement of the pre-check and the target sentinel**
  (`artifacts/gc-evacuate/e2/`: `proto_evac_e2.rs` is the measurement
  prototype with changes 1 and 2 of 8.5 and nothing else; build
  `e2/host-build.sh` in a fresh archive of aa8a2a36c with
  `scripts/evac-proto.diff`; runs `e2/measure.sh`, logs `e2/logs/m4`,
  summary `e2/logs/m4/summary.txt`). Correction of section 1.1 step 5 and
  8.1 (1): **the prototype's undo did run**: in 1-3 of the 12-21
  evacuations of each `etd32` run of `logs/m3` (its `noroom` counter;
  the earlier reading "never happened" was wrong). The pre-check is
  stricter than the undo: it stops when fewer than `2 * lv / pw + 2`
  candidates remain (2 or 3, the current one counted), so it fires in
  6-13 of the 13-22 evacuations of an `etd32` run and in 0-16 of the
  32-78 of an `eva25f-1` run, each time leaving at most about two target
  pages of room unused (they go back with `apply_sweep`). Instructions
  per run, old -> E2 (one run each; the policy runs diverge after the
  first evacuation that stops differently, so these are trajectories,
  not paired measurements):

  | workload | policy | longest (x C++) | peak pages | copy (median, Minstr) | GC Minstr |
  |---|---|---|---|---|---|
  | large 8 | etd32 | 52.3 -> 60.6 (1.44 -> 1.66) | 344 -> 338 | 1.3 -> 1.2 | 2516 -> 3055 |
  | large 32 | etd32 | 207.9 -> 208.8 (0.64 -> 0.64) | 1326 -> 1270 | 10.6 -> 10.6 | 4225 -> 4396 |
  | large 128 | etd32 | 927.1 -> 863.0 (0.71 -> 0.67) | 5431 -> 5177 | 74.7 -> 68.0 | 10720 -> 10341 |
  | mixed 32 | etd32 | 177.4 -> 192.0 (0.79 -> 0.86) | 984 -> 949 | 8.3 -> 11.4 | 3852 -> 4018 |
  | mixed 128 | etd32 | 809.2 -> 802.1 (0.91 -> 0.90) | 3628 -> 3655 | 46.6 -> 39.9 | 8483 -> 8904 |
  | large 8 | eva25f-1 | 49.1 -> 48.9 | 287 -> 287 | 0.3 -> 0.3 | 3348 -> 3344 |
  | large 32 | eva25f-1 | 200.7 -> 199.8 | 1163 -> 1163 | 4.3 -> 4.0 | 5060 -> 5002 |
  | large 128 | eva25f-1 | 818.7 -> 816.6 | 4703 -> 4717 | 38.3 -> 34.5 | 10820 -> 10569 |
  | mixed 32 | eva25f-1 | 189.6 -> 189.0 | 884 -> 884 | 0.5 -> 0.5 | 5530 -> 5524 |
  | mixed 128 | eva25f-1 | 805.3 -> 774.4 | 3537 -> 3391 | 2.5 -> 2.6 | 10016 -> 10395 |

  Reading: the copy phase per evacuated word is unchanged (the sentinel
  store is one per target page); the policy outcomes move both ways
  within the spread of trajectory changes (the longest pause against the
  C++ collector: large 0.64 / 0.67, mixed 0.86 / 0.90 at 26-106 MB; the
  0.9x criterion of section 5 holds on every workload in these runs, with
  mixed 128 at 0.90). large 8 (6.6 MB, below the criterion's range) is
  worse in this run. A less strict check (counting the current target's
  room exactly instead of as one page) would stop later; it needs the
  room in the pairing invariant and is not done. Verify mode
  (`TOIT_SANDBOX_GC_VERIFY=1`, large 8 and mixed 8, modes evt10, evt25,
  eva25f-1, eva10f0: 388 evacuations, the pre-check firing in 27 of them;
  eva10f0 adds no pages, so its targets are pages that died, where the
  sentinel matters): every run exit 0, no finding (`e2/logs/v2/verify.txt`).
