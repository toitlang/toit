# Partial (evacuating) compaction: design, statement, prototype, verdict

## Status since 2026-12-26 (read first)

The evacuating collection was removed from the VM on 2026-12-26
(commit ce4e03ced): the C entry `toit_gc_collect_evacuate`, the crate feature
that exported it, the CMake option `TOIT_SANDBOX_RUST_GC_EVACUATE`, the
modes `rust-evacuate[-all]` and `rust-minor-evacuate[-all]`, the glue
(`SandboxRustCollector::add_targets`, `TwoSpaceHeap::rust_evac_room`), its
tests and its model-checker jobs (`gc-rebuild-evac*`,
`heap-quota-rust-evac-*`). For this document, per section:

- Sections 1, 2 and 8 except 8.8 (design, the abstract statement, stages
  E2 to E4):
  the proofs still verify (`evst::collect_ev`, `evbridge`'s
  `lemma_ev_spec`), but no product path calls them (verified/THEOREMS.txt
  part 2 lists `collect_ev` as called by no verified code).
- Sections 3 to 7, 8.8 and 9 (measurements, policy, verdict, plan, the glue,
  tests, model checker, device builds, reviews): about removed code and
  jobs. **Section 9.8 (the extension of `sandbox_gc_sweep_verdicts` to
  the evacuation, with H-GC-R's evacuation variant) is not in force for
  any code.**

## Historical: describes the collector before 2026-12-26; not in force

Branch `gc/evacuate` from `gc/pause-design` aa8a2a36c (a SIDE branch: it
carried the sweep's trusted text, PROPOSED then; both texts are in force
since 2026-12-19 by independent review, 9.8). Hosts only; the device code is unchanged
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
  (translation), E2 (the copy pass, section 8.5: `evsweep.rs`,
  `evcopy.rs`, the interface `evshared.rs`), E3b (the update pass,
  `evupdate.rs`) and E4 (section 8.7: `evst.rs`, the statement `ev_done`,
  the collection `collect_ev`, the tiling `lemma_ev_tiled`, the headline
  `evbridge2::lemma_ev_spec`: the evacuating collection is a spec
  `collection`; the entry `collect_evacuate` and its C symbol, proof side)
  done; E5 glue and trusted text (an extension of
  `sandbox_gc_sweep_verdicts`; what differs from S1-S6: section 8.8)
  is done on branch `gc/evacuate-e5` (section 9: glue, tests, the proved
  code measured: longest pause 0.63-0.88x the C++ collector's at
  19-106 MB, the text 9.8, in force since 2026-12-19).

*Correction (2026-12-15, TIME.md, branch gc/time-study):* the "C++
mark-sweep" column of 9.5.1 is the largest of the C++ collector's
growth-phase mark-sweeps (6.6 / 15.9 / 63.7 / 15.8 / 15.8 MB live), not a
mark-sweep of the row's live size; at the row's size the C++ collector
compacts. At equal live size a forced C++ mark-sweep costs 36.2 / 147.0 /
580.5 / 98.0 / 386.4 Minstr (20.0 / 56.0 / 309.5 / 66.2 / 262.2 Mcycles),
about what the proved sweep costs (0.85-0.93x in instructions). The
longest-pause ratios (against the C++ longest, its compaction) and 9.5.2's
total GC in instructions (scavenges included) stand. TIME.md sections 2-3.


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
| E4 | `evst.rs`, `evbridge2.rs`, `entry.rs` | the seal (`ev_seal`); `ev_pages`, `ev_done`, `lemma_ev_sw` (no evacuated page: `sw_done`); `lemma_ev_tiled` (kept: swept; targets: dense; evacuated: empty); `collect_ev` (budget 0 or no target: the sweep path); `lemma_ev_ipc`, `lemma_ev_spec` (the spec's `collection`); the proof side of the entry (`entry::collect_evacuate`, C entry behind the crate feature `evacuate`, no-panic and sizes); moved from E5 | 400-600 lines, 1 week | **done** (8.7), 22 items |
| E5 | glue, trusted text | C++: target pages through the quota's admission, budget, the policy, `apply_sweep` unchanged; the differences from S1-S6 listed in 8.8; model-checker jobs: the sweep harness's contract (any tops, 0 anywhere) plus changed root and node words (as a compaction); trusted text (an extension of `sandbox_gc_sweep_verdicts`), independent review, the owner | 1-2 weeks | **done on `gc/evacuate-e5`** (section 9): glue, verify mode, tests, measurements, model-checker mode (slow-tier verdicts: 9.8 (e)), text 9.8 (in force since 2026-12-19 by independent review) |
| E6 | `evfused.rs` | optional: the sweep of a kept page and its update in one walk (the selection then uses the previous collection's live counts or a cheap per-page count) | 2-3 weeks | after measuring E1-E5 |

Rules kept: new modules only, both word sizes, no assume / external_body /
trusted additions, no rlimit raise. **What the C++ glue and its trusted text
need**: the result's shape is the sweep's, so `sandbox_gc_sweep_verdicts`
(SWEEP.md 6.1) extends rather than a new assumption: (i) its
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
sections 8.5-8.6; E3b: 743 on its branch; the merge 824; stage E4: 846,
section 8.7.)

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

### 8.7 Stage E4: proved (branch `gc/evacuate-e4`, 2026-12-10) [proved]

Branch `gc/evacuate-e4` from `gc/evacuate-e2` (723de65cf) with
`gc/evacuate-e3b` (16592c0f9) merged first (3742ab1a3: `evshared.rs`
identical on both sides; `lib.rs`, the status table and `THEOREMS.txt`
resolved as the union; `verified/gc/check.sh` green, 824 verified in each
configuration). No existing statement or proof changed.

**Modules** (new):

- `src/evst.rs` (722 lines, 17 items): the statement, the tiling,
  the seal and the assembly.
- `src/evbridge2.rs` (bridge configuration only, 2 items): `lemma_ev_ipc`
  and the headline `lemma_ev_spec`.
- `src/entry.rs`: `collect_evacuate` (verified) and the C entry
  `toit_gc_collect_evacuate` (crate feature `evacuate`, which implies
  `sweep`); `Cargo.toml` and `nopanic/Cargo.toml` the feature;
  `verified/TRUSTED.toml` the forwarding item, as the sweep's.
- `tests/collect.rs`: `run_ev` (the evacuating collection on a concrete
  heap with pages of garbage added, checked as `run_ip`'s result against
  the reference, plus: the live words, the targets' tops add up to the
  words moved, no target held a survivor, nothing moves without an
  evacuated page) and five tests: `evacuate_sparse_page` (exactly one page
  evacuated into one target, 4 words, a root and a heap slot updated),
  `evacuate_budget_zero`, `evacuate_no_target`,
  `evacuate_targets_too_small` (one target, the pre-check asks for two:
  nothing evacuated), `random_evacuations` (300 random heaps with weak
  maps and finalizer nodes, random budgets, occupancy limits and added
  pages). `check.sh`: the no-panic link of the evacuating entry.

**The statement** (`evst.rs`):

```rust
/// The pages after an evacuation of `ev` into `tg` with placement `pl`.
pub open spec fn ev_pages(c, h, mk, ev, tg, pl, tp, tus) -> bool {
    &&& ev_ok(c, h, mk, ev, pl)
    &&& forall|j| marked(mk, j) && from(h, j) && ev.contains(fpg(h, j)) ==> tg.contains(dpg(pl, j))
    &&& forall|p| ev.contains(p) ==> 0 <= p < c.nf && tus[p] == 0
    &&& forall|p| tg.contains(p) ==> 0 <= p < c.nf && !ev.contains(p) && mfree(h, mk, p)
            && 1 <= tus[p] <= c.pw - 1 && tp[(p, tus[p])] is a zero word
            && tdense(c, h, evobjs(h, mk, ev), pl, p, tus[p])
    &&& forall|p| 0 <= p < c.nf && !ev.contains(p) && !tg.contains(p) ==> swept(c, h, mk, tp, p, tus[p])
}
/// THE EVACUATING COLLECTION'S STATEMENT: sw_done with ev_ok's placement for
/// the identity and ev_pages for "every page swept".
pub open spec fn ev_done(c, h, st, rptr, rv, nodes, nm, ncb, nn, tused, mk, ev, tg, pl, lw) -> bool {
    exists|hs, nodes2, hw, nodesw, hf, main|
        hide_ok(c, h, hs, nodes, nodes2, ncb) && weak_ok(c, hs, hw, nodes2, nodesw, ncb)
        && heap_ok(c, hs) && heap_ok(c, hw) && heap_ok(c, hf)
        && ip_collected(c, hf, st, rptr, rv, fin_roots(rv, nodesw), tused, c.nf as int)
        && fin_done(c, hw, hf, st, rv, nodesw, nm, ncb, nn, main)
        && (the nodes' keys, lambdas, kinds as given)
        && ev_pages(c, hf, mk, ev, tg, pl, st.tp, st.tus)
        && lw == tlive(hf, mk, c.pw, c.nf)
}
pub proof fn lemma_ev_sw(...)          // no evacuated page: the sweep
    requires ev_done(c, h, st, ..., mk, ev, tg, pl, lw), ev == Set::empty(),
    ensures  sw_done(c, h, st, rptr, rv, nodes, nm, ncb, nn, tused, mk, lw);
pub proof fn lemma_ev_tiled(c, h, mk, ev, tg, pl, tp, tus, oc: OCtx, h2, ol, op)
    requires ctx_ok(c), heap_ok(c, h), mbk_ok(h, mk), ev_pages(c, h, mk, ev, tg, pl, tp, tus), oc.no == c.nf,
             forall|p| 0 <= p < c.nf ==> oend(oc, p) == tus[p],
             ol = the marked objects at their new places pl[j], sizes of h2 = sizes of h, op = tp below the tops,
    ensures  otiled(c, oc, h2, ol, op), obounds(oc, h2, ol), oapart(h2, ol);
pub fn collect_ev(c, m, l, rptr, rlen, nptr, ncb, nn, tused, budget, maxocc, Ghost(h), Ghost(rv), Ghost(nodes),
                  Tracked(st), Tracked(ro), Tracked(mtp), Tracked(ltp), Tracked(mb), Tracked(lwm), Tracked(nm), Tracked(tup))
        -> (r: Option<(usize, usize, Tracked<Mk>, Ghost<Set<int>>, Ghost<Set<int>>, Ghost<Map<int, (int, int)>>)>)
    requires collect_sw's preconditions and the line words (lctx_ok, ltab_ok, lshape: derive's E3),
    ensures  Some((lw, moved, mk, ev, tg, pl)) =>
                 ev_done(c, h, ip_st(c, h, mk, pl, st.fp, st.rp, tup, c.nf), rptr, rv, nodes, nm, ncb, nn, tused, mk, ev, tg, pl, lw)
                 && lw <= nf * (pw - 1) && lw < nf * pw < usize::MAX
                 && (budget == 0 ==> ev == {} && tg == {})
                 && forall|p| 0 <= p < nf ==> (kword(lwm, p) == TG_MARK <==> tg.contains(p)),
             None => st, nm, lwm, tup unchanged;
// evbridge2.rs
pub proof fn lemma_ev_ipc(...) requires ev_done(...), ensures ipc_done(c, h, st, rptr, rv, nodes, nm, ncb, nn, tused);
/// THE EVACUATING COLLECTION IS A SPEC COLLECTION.
pub proof fn lemma_ev_spec(ap, cb, s, n0, c, h, st, rptr, rv, nodes, nm, ncb, nn, tused, mk, ev, tg, pl, lw)
    requires ctx_ok(c), heap_ok(c, h), ev_done(...), (lemma_ipc_spec's spec-side hypotheses),
    ensures  exists|hf| heap_ok(c, hf) && sw_spec(ap, cb, c, s, h, hf, st);
```

`collect_ev`: `check_ftab`, `trace_ip`, `evsweep::sweep_lv`; then, if
`budget == 0` or `has_cand` finds no page of top 0 after the sweep, the
sweep path: no copy, no update (the roots and node slots keep their words),
`ev = tg = {}`, `pl = ploc` (`lemma_sw_path`: `sweepst::lemma_sweep_objs`
and `lemma_fate_ip` as `collect_sw`, `lemma_ploc_ev`); else `evacuate`
(its `ev_pre` from the sweep: `lemma_ev_pre`), `ev_update_heap`,
`lemma_fwd_frame`, `ev_update_roots`, `ev_update_nodes` (for a ghost state
with the evacuation's address map; `fin::lemma_fate_same` moves the fates
to the final state), `ev_seal`, and the assembly `lemma_ev_path`:
`lemma_ev_after` (the destinations' words survive the seal: every
destination is below its page's top, which is not 0; `evplace::pl_tops`;
`ev_pages` from `ev_copied` through `lemma_uframe_swept`,
`lemma_uframe_top` and `lemma_seal_swept`), `lemma_ev_in`,
`lemma_pl_objs`, `lemma_ev_intro`.

Design decisions and findings:

1. **The seal is needed** and is one more pass over the table (`ev_seal`:
   a zero at word 0 of every page whose top is 0; the evacuated pages'
   word 0 may hold a forwarding word, the pages of top 0 that were not
   evacuated already have the zero from the sweep). E2 writes the targets'
   sentinels, not the evacuated pages'. It runs after the nodes' update
   (the last reader of the forwarding words). Cost: `nf` loads of `tused`
   and a store per page of top 0.
2. **A budget of 0 or no target is the sweep**, in cost too: the two tests
   come before the copy, so neither the copy nor the update pass runs
   (`has_cand`: one load per page until a page of top 0 is found). Proved:
   `budget == 0 ==> ev == {}`, and `lemma_ev_sw` gives `sw_done` from
   `ev_done` when `ev` is empty: the glue can call one entry. "No target"
   is a property of the executable path (no page of top 0 after the
   sweep); it is not stated in the postcondition beyond `ev_done`.
   When targets exist but `evacuate` moves no word (the pre-check refuses
   the first chosen page, too few targets for it, or the selection takes
   no page), the collection is the sweep as well: no update pass, no seal.
   Done in stage E5 (8.9): `evacuate` ensures that 0 words moved means no
   page evacuated, no target and nothing changed, and `collect_ev`
   ensures `moved == 0 ==> ev == {} && tg == {}`; tested
   (`evacuate_targets_too_small`, `evacuate_nothing_chosen`).
3. **Words moved.** `collect_ev` returns `evacuate`'s count; the C entry
   returns only `lw + 1` (as the sweep's). The glue can get the words
   moved, for the 1.25x rule of section 4, as the sum of the new tops of
   the pages whose first line word is `TG_MARK` (proved: exactly the
   target pages; each is dense with copies up to its top), before it
   reuses the line-word table. The cargo tests check that this sum equals
   the returned count.
4. **The live words and the tops.** `collect_sw` ensures `lw <= stops(tup)`
   (the live words at most the sum of the new tops), which the glue's S3
   checks at run time and which SWEEP.md tags as proved. For the
   evacuation it is true (kept pages: live words below their tops; target
   pages: their tops are their copies' words; evacuated pages: their live
   words went to the targets) and **proved in stage E5** (8.9: a word
   count through E2's copy pass, `evcopy::esum`): `collect_ev` ensures
   `lw <= stops(tup) && stops(tup) <= nf * (pw - 1)` in `collect_sw`'s
   form. The glue's run-time check (S3: live words above the tops' sum
   stops the VM) is proved never to fire for an evacuation either; it
   stays, as for the sweep.
5. **The frame.** As for the sweep: the collection has permissions for the
   heap's pages (`fshape`), the roots, the node slots, `tused`, the mark
   bits and the line words, and nothing else; `ev_done` states every word
   it cares about. The line words afterwards: `TG_MARK` exactly on the
   targets, `EV_MARK` or the live words elsewhere (unspecified beyond the
   `TG_MARK` equivalence); the mark bits as the trace left them (the glue
   clears them, S6).
6. **No panic path: two changes to E2's executable code.** The first
   no-panic link of the evacuating entry found two division-by-zero checks
   and one bounds check that the compiler kept (E2's code had never been
   linked for a device target): `evsweep::ev_hist` (`lv * 64 / cap` and
   `hist[b]`) and `evcopy::ev_pages` (`lv * 64 / cap`, `2 * lv / c.pw`).
   Fixed by tests that always hold (proved: `cap = pw - 1 >= 1`, `b <= 64`)
   and let the compiler drop the checks: `if cap != 0 { .. if b < 65 { .. } }`
   in `ev_hist`, `&& cap != 0 && c.pw != 0` added to `ev_pages`' selection
   test. No statement or proof changed (the added branches are dead; Verus
   checked both files unchanged otherwise); no behaviour change.
7. **`collect_ev` and `entry::collect_evacuate` are `#[inline]`.** With
   `collect_ev` an ordinary public function, the default device staticlib
   had the same code but two functions (`icollect::node_word`,
   `update::new_word`) in another place in the object (`cmpcode.sh`: the
   sections equal as a set, their order not); bisected (one change at a
   time in a copy of the tree) to `collect_ev` being compiled: not the
   entry alone, not decision 6. An `#[inline]` function is compiled only
   where it is used, i.e. into the C entry with the feature `evacuate`, so
   the device library is byte-identical again. (A first fix with
   `#[cfg(..)]` on the module was dropped: the audit counts a `cfg` as an
   escape hatch, i.e. a trusted addition.)

**Executable code** = the prototype's (`proto_evac.rs` with E2's changes
of 8.5) plus the seal and the two tests of decision 2; the prototype's
`c.nf < 2` exit is subsumed (one page: no page is both a target and a
candidate for evacuation). The update and copy passes are E2's and E3b's,
unchanged but for decision 6. Nothing to re-measure beyond the seal (one
table pass, below the measurement's resolution: the selection's table pass
measured below 0.01 M instructions at large 128).

**The entry** (proof side only): `entry::collect_evacuate(base, .., tused,
budget, maxocc) -> (r: usize) ensures r == 0 || 1 <= r <= nf * pw` =
`derive(.., smin = usize::MAX, ..)` then `collect_ev`, as `collect_sweep`.
C symbol `toit_gc_collect_evacuate` behind the crate feature `evacuate`
(implies `sweep`), listed in TRUSTED.toml as a plain forwarding item,
as the sweep's (PROPOSED then). No C++ glue, no CONTRACTS.toml or TRUSTED.md
text (E5). The TRUSTED.toml justification was reviewed independently
(a separate agent, read only): the forwarder passes all 24 arguments in
order and returns the result unchanged; its two remarks (name `smin`, and
`budget`/`maxocc` forwarded without a precondition) are in the text.

**Checks** (logs `artifacts/gc-evacuate/logs/e4-*`; the machine was loaded,
load average 30-110, so the times are not comparable):

- `verified/gc/check.sh` all sections: gc / gc-host / gc32 / gc32-host
  **846 verified**, 0 errors each (824 before: +22, `evst`, `evbridge2`
  and `collect_evacuate`); escape hatches unchanged in kind, the one new
  plain item listed; cargo tests 37 + 37 (5 new); no panic paths, sizes of
  the existing entries unchanged (in-place 5056 / 4702, sweeping 3476 /
  3228 bytes), **evacuating collection 5316 bytes (riscv32imac) / 5424
  bytes (thumbv7m)** (entry, trace, sweep with live words, copy, update,
  seal) (`e4-checks-gc.log`, `e4-checks-gc-tests.log`).
- `verified/check.sh --only verus,verus32,verus-cargo,verus-gc,
  rlimit-margin,audit`: passed; the spec and core sections in
  `e4-checks-gate.log` (its audit then failed on the `cfg` of decision 7's
  first fix, since removed), `verus-gc`, `rlimit-margin` and `audit` again
  on the final sources with the same `--logs` (`e4-checks-gate2.log`). No
  function above 50 %; the new ones at most 7.3 % (`lemma_ev_tiled`, 64
  bits; 5.9 % at 32), `collect_ev` 3.1 %, all others below 1 %.
  `THEOREMS.txt` regenerated: top-level `lemma_ev_spec` (the headline),
  `lemma_ev_sw`, `lemma_ev_tiled`; exec entry point `collect_evacuate`
  (the E2/E3b functions it calls and the E1 lemmas it uses are no longer
  top-level).
- Device staticlib (`gc-generational/cmpcode.sh` against 19d816fff):
  xtensa and thumbv7m identical after normalization, .text 120845 /
  107174 bytes (`e4-checks-cmpcode.log`; decision 7).
- Seed/name stress (`gc-generational/bench_crate.sh`, widths 64 and 32,
  crate names lib / toit_gc / zzz, Z3 seeds 0-3: 24 whole-crate runs;
  `e4-stress.log`): no function failed in any run; `lemma_ev_tiled`
  4.9-14.4 %, `collect_ev` 1.9-3.8 %, every other new function below 1 %;
  the crate's widest unchanged (`places::lemma_inner_step` 41.1 %,
  `fin::fin_node` 39.8 %). (The runs saw the sources with decision 7's
  first fix; the attribute change does not touch a proof.)

**What remains** after E4 (none of it on this branch): E5 (8.8); the
proof of `lw <= stops(tup)` for the evacuation (decision 4: a word count
through E2's copy pass); skipping the update pass when `evacuate` moved
nothing (decision 2: needs `ev` empty in E2's postcondition for 0 words);
time on a quiet machine (section 5). The two proof items are done in 8.9.

### 8.8 For stage E5: what the glue must do after `toit_gc_collect_evacuate`, against the sweep's S1-S6

Not a trusted text (E5 writes that, with an independent review and the
owner); the list of differences from `sandbox_gc_sweep_verdicts` (SWEEP.md
6.1), each with what E4 proved. Same call shape as `toit_gc_collect_sweep`
plus two words, `budget` (words) and `maxocc` (per cent; any values are
safe: `evacuate` is proved for all, `maxocc >= 100` acts as 100); same
return value (0: table refused, nothing written; else live words + 1).

- **Before the call: target pages.** The glue may add pages to the table
  before the call (the prototype: 1.25x the words the last evacuation
  moved, in pages, plus 2; the first time a quarter of the pages). What it
  must guarantee about them is **nothing beyond `derive`'s checks of every
  page** (design point 4, confirmed by the proof): `collect_ev` has
  exactly `collect_sw`'s preconditions plus the line words (`lctx_ok`,
  `ltab_ok`, `lshape`: entry_ok's E3, which the compacting entry already
  asks for), and `evacuate` takes as targets the pages with top 0 after the
  sweep, i.e. with no marked object (`evcopy::lemma_top0_mfree`), whatever
  their words are. So an added page is a heap page of the heap's page size,
  in the table in address order (`check_ftab` refuses the table
  otherwise: nothing written), with its mark-bit and line-word permissions
  as for every page (entry_ok E3; `ObjectMemory::allocate_chunk` gives
  them); no sentinel, no clearing, no content needed. **The quota**: added
  pages are heap pages; they must be taken through the same admission as
  any page (the heap quota and the sandbox floor), not beside it; the
  prototype added them without looking at the quota (3.5: the
  `sweep-refusal-test` refusal moved from the 2026th to the 2024th chunk).
  At the quota or the bound no page is added and the policy compacts (as
  today); a page that cannot be had is not an error (fewer targets: the
  pre-check evacuates less or nothing).
- **S1 (roots)**: the same write-back of every root slot, but the values
  are **new** for survivors of evacuated pages (as after a compaction):
  proved `update::roots_upd` under the evacuation's address map
  (`ip_collected`'s roots under `st.addr2 = naddr(pl)`). The sweep's
  "the values written back are the ones read" holds only with no evacuated
  page (`lemma_ev_sw`; with `budget == 0` or 0 words moved proved).
- **S2 (verdicts)**: unchanged, except that KEEP and QUEUE write back key
  and lambda words that may be **new addresses** (as after a compaction:
  `sandbox_gc_verdicts`' wording); proved `node_out` for the evacuation's
  state (`icollect::lemma_fate_ip` through `evupdate::ev_update_nodes`).
  The FREE address and size are read before the call as today (an external
  block is not a heap object; nothing moves it).
- **S3 (pages)**: the same rule (the pages with a non-zero top in table
  order, sentinels at the new tops, at most one page of top 0 kept as the
  spare, the rest freed once). The pages of top 0 now include **the
  evacuated pages** and the unused added pages: they are freed (or kept as
  the spare) as today. Freeing an evacuated page is safe: no live
  reference points into it (`ip_collected`: every root, node slot and
  live object's reference slot holds a new address, on a page with a
  non-zero top). The pages with a non-zero top include the **target
  pages**, possibly pages the glue added. The run-time checks stay; the
  third one ("live words above the sum of the tops" stops the VM) is
  proved never to fire for an evacuation as for a sweep (8.7 decision 4,
  stage E5 in 8.9). SWEEP.md's "proved: a page with top 0 holds no
  marked object; no word of a marked object changed" is replaced by:
  the copies hold the survivors' words under the new address map
  (`slide::slid`), the kept pages' marked objects are where they were.
- **S4 (allocation page)**: unchanged; the last page with a non-zero top
  may be a target page (dense up to its top, a zero sentinel there:
  `lemma_ev_tiled` gives the tiling, so bumping from its top keeps it
  tiled, as for a kept page).
- **S5 (accounting)**: unchanged formula, `copying_waste_ = (sum of the
  tops - (r - 1))` words: the fillers of the kept pages (target pages are
  dense). Its non-negativity is the run-time check of S3 (proved for the
  evacuation as for the sweep, see above). `Space::size` counts the target pages kept.
  The 1.25x rule needs the words moved: the sum of `tused[p]` over the
  pages whose first line word is `TG_MARK` (proved: exactly the targets),
  read before the line-word table is rebuilt.
- **S6 (mark bits)**: unchanged (cleared on every page before the call
  returns). New: the line words are written by the collection (each
  page's live words, `EV_MARK`, `TG_MARK` in the first line word); the
  glue must treat the line-word table as scratch, as it does for a
  compaction (`places` rewrites it).
- **No stack shrinks** (`smin` is the largest word, as for the sweep):
  the stack-slack paragraph of SWEEP.md 6.1 applies unchanged; an
  evacuated stack is copied whole.
- **Outside the text**: the policy (`etd32` of section 4: trigger, budget
  25 % of the table's words, `maxocc` 90, the added pages), CMake option
  and knob names, and the model-checker jobs (the sweep harness's contract
  widened by changed root and node words, as a compaction's).

### 8.9 Stage E5 proof gaps (branch `gc/evacuate-e5-proofs`, 2026-12-10) [proved]

Branch `gc/evacuate-e5-proofs` from `gc/evacuate-e4` (f08ba9c60). Closes
decisions 2 and 4 of 8.7. No statement outside the `ev*` modules changed;
new items only in `evcopy.rs` (10) and `evst.rs` (1).

**(a) The live words and the tops** (decision 4). A word count beside
`cinv`, not in it (no existing lemma of the copy invariant changed):

```rust
/// The sweep's tops `tup0` of the pages 0 .. n, the live words instead for the evacuated pages `ev`.
pub open spec fn esum(h, mk, pw, tup0, ev, n) -> int    // sum of (if ev.contains(p) { lsum(h, mk, p, 0, pw) } else { tup0[p] })
```

`copy_page` carries `stops(tup) + tc == esum(.., s0.ev, ..) + w` (`w` the
words placed from the page, `lsum` up to the walk's position; a target
switch keeps it: `switch_target` ensures `stops(new) == stops(old) + tc`,
the current target's top being 0 in `tused` by `cinv`, `lemma_cnt_facts`);
at the page's end `w == lv` (`swlive::lemma_lsum_end`). `ev_pages` carries
`stops(tup) + tc == esum(.., cs.ev, ..)`: the page's top `tup0[p]` set to
0 replaces it by its live words (`lemma_stops_set`, `lemma_esum_ins`).
`evacuate` closes the last target and gets `stops(tup) == esum(.., ev, ..)
>= tlive` (`lemma_esum_ge`: each page's live words at most its sweep top,
`ev_pre`) and every top at most `pw - 1` (`lemma_ev_count`, from
`ev_copied`). New postconditions:

```rust
// evcopy::evacuate
    tlive(h, mk, c.pw as int, c.nf as int) <= stops(*final(tup), c.nf as int),
    stops(*final(tup), c.nf as int) <= c.nf * (c.pw - 1),
// evst::collect_ev, Some((lw, moved, mk, ev, tg, pl)) (as collect_sw):
    && lw <= stops(*final(tup), c.nf as int) && stops(*final(tup), c.nf as int) <= c.nf * (c.pw - 1)
```

So the glue's run-time check of S3 ("live words above the sum of the
tops" stops the VM) is proved never to fire for an evacuation, as for the
sweep; it stays. Size: about 190 lines in `evcopy.rs` (definitions,
lemmas, invariants).

**(b) No update pass for 0 words moved** (decision 2). New postconditions:

```rust
// evcopy::evacuate
    r.0 == 0 ==> r.1@ == Set::<int>::empty() && r.3@ == Set::<int>::empty()
        && *final(fp) == *old(fp) && *final(tup) == *old(tup) && *final(lw) == *old(lw),
// evst::collect_ev, Some((lw, moved, mk, ev, tg, pl)):
    && (moved == 0 ==> ev@ == Set::<int>::empty() && tg@ == Set::<int>::empty())
```

What is true when 0 words moved: no page evacuated and **no target used**
(`tg` empty: a target is only left after a copy on it), and nothing the
copy pass may write changed (heap words, `tused`, line words), so the
target candidates keep top 0 and their words; `ev_done` holds as for the
sweep path (`lemma_sw_ret` = `lemma_sw_path` plus "no first line word is
`TG_MARK`", used by both paths). `collect_ev` returns right after
`evacuate` when it moved nothing: no `ev_update_heap`/`_roots`/`_nodes`,
no seal. `ev_pages` carries `wm == 0 ==> cs == cs_init(h) && tc == 0 &&`
the words, tops and line words of its entry.

**One change to E2's executable code**: the page loop's selection test
`t != 0` (the page's top, a load of `tused[p]`) is replaced by `lv != 0`
(its live words, already loaded): every evacuated page then moves at least
one word, which (b) needs (the sweep's statement allows a page with a
non-zero top and no live words, though `sweep_page` never leaves one:
its top grows only with a marked object). `lemma_sel_lv`: live words in
the first line word of a page not evacuated imply a non-zero top (a kept
page: `kword == lsum <= tup0`, and `TG_MARK`, `EV_MARK` exceed `pw - 1`).
On every heap the sweep produces the two tests select the same pages; one
load per page less. Nothing to re-measure beyond that.

**Checks** (logs `artifacts/gc-evacuate/e5/logs/proof-e5-*`; machine
loaded, load average about 30):

- `verified/gc/check.sh` all sections (`proof-e5-checks-gc.log`): gc /
  gc-host / gc32 / gc32-host **858 verified**, 0 errors each (846 before:
  +12); escape hatches unchanged (3 entries); cargo tests 38 + 38
  (`evacuate_nothing_chosen` new; it and `evacuate_targets_too_small`
  take the new path); no panic paths, sizes of the existing entries
  unchanged (in-place 5056 / 4702, sweeping 3476 / 3228 bytes),
  evacuating collection 5316 -> 5340 bytes (riscv32imac) and 5424 -> 5434
  bytes (thumbv7m) (the skip path's return, less the `tused` load).
- `verified/check.sh --only verus,verus32,verus-cargo,verus-gc,
  rlimit-margin,audit --logs .../e5/logs/gate` (`proof-e5-checks-gate.log`):
  passed; no function above 50 %; `THEOREMS.txt` unchanged (no new
  top-level theorem). The changed functions: `copy_page` 5.7 % (64 bits) /
  7.1 % (32 bits) (the widest; E2 reported 5.4 %), `collect_ev` 1.7 / 3.1 %,
  `ev_pages` 1.4 / 1.3 %, `evacuate` 1.1 / 1.2 %, `switch_target` 0.2 %;
  the new lemmas at most 0.3 % (`lemma_sw_ret`; the `evcopy` ones at most
  0.11 %).
- Device staticlib (`gc-generational/cmpcode.sh` against 19d816fff,
  `proof-e5-checks-cmpcode.log`): xtensa and thumbv7m identical after
  normalization, .text 120845 / 107174 bytes (`collect_ev` stays
  `#[inline]`).

## 9. Stage E5: glue, verify mode, tests, measurements, model checker, proposed text

Branch `gc/evacuate-e5` from `gc/evacuate-e4` (f08ba9c60), a SIDE branch
like its base: it carried the sweep's text and added the evacuation's (9.8), both
PROPOSED then; both are in force since 2026-12-19 by independent review
and applied to CONTRACTS.toml, TRUSTED.md, docs/sandbox-guarantee.md and
`heap_quota_rust.cc` (H-GC-R with its evacuating variant) on branch
`integrate/collectors` (9.8 scope change 5; 9.11).
Hosts only. Copy, scripts and logs:
`opentoit-sandbox-artifacts/gc-evacuate/e5/`.

### 9.1 The glue (`src/sandbox_gc.cc`, CMake `TOIT_SANDBOX_RUST_GC_EVACUATE`)

- **Build.** CMake option `TOIT_SANDBOX_RUST_GC_EVACUATE` (default off):
  `verified/CMakeLists.txt` enables it only together with
  `TOIT_SANDBOX_RUST_GC_SWEEP` on a host build (`NOT TOIT_IS_EMBEDDED`;
  no Kconfig exists for it), staticlib feature `sandbox-gc-evacuate`
  (= `sandbox-gc-sweep` + `toit_gc/evacuate`), compile definition
  `TOIT_SANDBOX_RUST_GC_EVACUATE` (`src/CMakeLists.txt`). Every C++ line
  of this stage is under that definition, except the host build's
  release profile setting of 9.5.0 (Cargo, hosts only).
- **Modes.** `TOIT_SANDBOX_GC=rust-evacuate` (untrusted processes) and
  `rust-evacuate-all` (every format-2 process): sweep modes
  (`rust_sweep_` is set, so every sweep rule and the generational
  exclusion apply) with `rust_evac_` set.
- **The decision** is the sweep policy's with one more reason,
  `SWEEP_EVAC` (9.2); `TwoSpaceHeap::collect` then sets the collector's
  evacuate flag.
- **Target pages before the call** (`SandboxRustCollector::add_targets`):
  after the tables for the heap's own `nf` pages are had (else the
  collection is skipped, nothing changed, as before), `k = min(want,
  room / page)` pages, `want` = a quarter of the pages the first time, else
  1.25 times the words the heap's last evacuation moved, in pages, plus 2
  (the prototype's rule; since the review round of 9.11: "the first time"
  is "while no evacuation since the last compaction moved a word", a
  compaction resets it, and `want` is at most a quarter of the pages plus
  2; a trusted heap takes the pages from the page pool first; a sandbox's
  room above the growth mark is less the start bytes);
  `room = TwoSpaceHeap::rust_evac_room()`: the
  bytes the heap quota leaves above the heap's pages and external memory
  (as `ObjectHeap::reserved_heap_bytes`, saturating; unlimited without a
  quota), for a sandboxed process at most `Process::sandbox_heap_room()`
  (the floor). The tables for `nf + k` pages are reserved first; if that
  fails, no page is added (the tables for `nf` stay: the collection is
  never skipped with pages added). Then each page is taken from
  `ObjectMemory::allocate_chunk` only while `rust_evac_room()` is at least
  a page (each on its own: the floor's room shrinks as the system heap
  gives pages), a sentinel written at its start, appended to the page
  list; a page that can't be had ends the additions (fewer targets). The
  collector needs nothing of their contents (8.1 (4)).
  - **The prototype's slip, fixed**: it added pages without any admission.
    A first version here admitted them by `max_external_allocation()` (as
    `copying_allocate_slow` does for the mutator's pages); that is the
    heuristic limit that asks for a collection (twice the heap after the
    last one), so a collection asked for by it has less than a page of
    room by definition and **no sandboxed heap ever evacuated** (the quota
    tests found it: 0 evacuations). The admission is now that of a page
    taken right after a collection, when `ObjectHeap::gc` installs the hard
    limit (`limit_ = max_heap_size_`) for the rest of the primitive: the
    quota and the floor.
- **The call**: `toit_gc_collect_evacuate` with the sweep's tables, budget
  `nf * pw / 4` words (`nf` with the added pages), `maxocc`
  `rust_evac_maxocc()` (90; host test knob `TOIT_SANDBOX_GC_EVAC_MAXOCC`;
  any value safe). `r == 0` stops the VM.
- **After the call**: the words moved, `sum(tused[i])` over the pages whose
  first line word (`*ltab[i]`) is `TG_MARK` (`0xfffffffe`), tops below `pw`
  only, read right after the call (nothing writes the line words before
  the next collection; proved: exactly the target pages, 8.7 decision 3);
  the roots written back (their values may be new addresses); the verdicts
  applied by `rust_gc_apply_verdicts` (KEEP/QUEUE write back key and lambda
  words that may be new); then **`apply_sweep`, unchanged**: sentinels at
  the non-zero tops, the page list from the non-zero tops in table order
  plus at most one page of top 0 (evacuated and unused target pages have
  top 0), the others freed (or pooled), the live-words check against the
  tops' sum, the waste recomputed, the window, mark bits cleared.
  `TwoSpaceHeap::collect` stores the words moved (when non-zero) for the
  next `want`. The trace (`TOIT_SANDBOX_GC_SWEEP_TRACE`) prints
  `[rust-sweep] evacuate ... moved_kb= targets=` lines and a second summary
  line.
- **Not combined** with the tail-nursery modes (the sweep's `FATAL` in
  `enable_copying_gc` covers it: `rust_sweep_` is set).

### 9.2 The policy

`TwoSpaceHeap::rust_sweep_decide`: every rule of the sweep policy before
the waste rule is unchanged and comes first (try-hard, a heap collected on
behalf of another process, a bound: a refused page at the floor or by the
system, a refused external allocation, the system below the growth mark,
where for a trusted heap the bound rule drops the growth mark (and with
its value 2 a refused page; SWEEP.md 6.1; the system process's heap keeps
both unless the waste rule counts its tails: `TOIT_SANDBOX_GC_WASTE_TAILS`
1 or 2 with generations active for it); the quota; a forced
decision; below `TOIT_SANDBOX_GC_SWEEP_MIN_KB`). After a refused page no
evacuation is chosen, forced or not: the later rules decide as for a
sweep (the quota, a forced decision, the minimum size, the waste rule; a
forced evacuation sweeps). (The bound rule's
sentences: in force since 2026-12-19 by independent review,
`review-bound-rule/`.) Then,
in the evacuate modes: if the last sweep's waste is at least max(1 page,
1/E of its kept pages), E = `TOIT_SANDBOX_GC_EVAC_DIV` (default 32, the
prototype's `etd32`; 0 never) and `rust_evac_room()` leaves two pages,
**evacuate**; otherwise the sweep's waste rule (1/8 by default) decides
between a sweep and a compaction (the fallback when no target page can be
had). Test knob `TOIT_SANDBOX_GC_SWEEP_FORCE=evacuate`: every decision the
rules leave to the size and waste rules evacuates (in the sweep modes it
sweeps).

### 9.3 Verify mode (`TOIT_SANDBOX_GC_VERIFY=1`)

`verify_sweep` runs after an evacuation as after a sweep (the result has
the sweep's shape): every page with a non-zero top walked object by object
from its start to exactly its top (the sentinel there); fillers are the
one-word filler only and their bytes the waste; the objects' bytes the
live bytes; every reference of the roots, the finalizer roots and every
object below a top is the start of a kept object below the top of a page
of the table (`RustGcChecker` with every page: a page of top 0 has no
address below its top, so **no reference into an evacuated page** or any
page of top 0 passes); the reachability walk reaches exactly the kept
objects; then every page of top 0 and the rest of every page after its
sentinel are poisoned. New for the evacuation: the pages whose first line
word is `TG_MARK` have a non-zero top and no filler (dense), their tops add
up to the words moved, at most the budget; the pages whose first line word
is `EV_MARK` have top 0. And in `add_targets`: the heap with its target
pages is within its quota.

### 9.4 Tests and test suites

- `tests/sandbox/rust-gc/evacuate-test.toit` (registered with the option;
  verify mode): `kinds` (every object kind interleaved live and dead,
  task stacks blocked in recursions, an eighth replaced per round,
  contents checked, every collection evacuating: 75 evacuations, 54
  moving objects into added pages), `weak` (weak maps and finalizers:
  86 evacuations, 77 moving), `deep` (four tasks 150-300 deep per round,
  stacks evacuated whole: 198, 196 moving), `policy` (the default policy
  on a growing fragmented heap: 235 sweeps, 233 evacuations, no waste
  compaction), `sequence` (a sandbox with a 3 MB quota: sweep,
  evacuation, sweep, compaction in this order), `quota` (below).
- `tests/sandbox/rust-gc/evacuate-refusal-test.toit`: the four refusal
  paths of `sweep-refusal-test.toit` (object allocation, external
  allocation, stack growth, a received service reply) with a collection
  every 8 pages (`TOIT_SANDBOX_GC_BUDGET=8`, so that collections happen
  below the quota, where target pages can be added). Results (steps):

  | path | compacting collector refuses at | target pages added, nothing moved (`FORCE=evacuate`, `MAXOCC=0`) | evacuate mode fits at 90 % | evacuate mode refuses at |
  |---|---:|---:|---|---:|
  | object | 2026 | 2026 | 1823 (2 moving evacuations) | 2026 (2) |
  | external | 51 | 51 | 45 (0) | 51 (0) |
  | stack | 6 | 6 | 5 (2) | 6 (2) |
  | receive | 992 | **991** | 892 (3) | 992 (3) |

  and in `evacuate-test`'s quota scenario: 2026 (compacting), 2026
  (target pages only), **2027** (policy, 2 moving evacuations); with every
  collection evacuating and no budget knob: **2023**; with the budget knob
  at 4 and E = 1000: **2021**. **Finding: the refusal step is not exactly
  the compacting collector's.** Every refusal still comes after a try-hard
  compaction (the tests check the trace), whose result holds exactly the
  live objects; but how many fit into the quota's pages depends on their
  order (each page's tail is lost), and the compaction packs in address
  order, which the evacuations changed (copies at the target pages'
  addresses) and an unused target page kept as the spare page changes
  (later objects at its address). Evidence: at the try-hard compaction
  both collectors fill 91 pages, with 2891 KB (compacting history) and
  2886 KB (evacuating history) live (`[rust-sweep] compact reason=hard`
  lines); with targets added but nothing moved the step is the compacting
  collector's on three paths and one step earlier on `receive`. The
  prototype's 2024 against 2026 (3.5) was probably this as well, not only
  its missing admission. The tests therefore require the step within 1 %
  of the compacting collector's (measured: within 0.25 %), a try-hard
  compaction before it, and the quota respected after the targets
  (verify mode). The proposed text states the per-heap claim accordingly
  (9.8, the policy).
- Sandbox ctests (`ctest -R ^tests/sandbox/`, 199 tests) with
  `TOIT_SANDBOX_GC=rust-evacuate-all`, verify mode, `SWEEP_MIN_KB=0`:
  **199/199** with the default policy (382 process summaries: 7727 sweeps,
  798 evacuations, 39 MB moved into 2959 added pages; compactions:
  try-hard 2459, quota 3875, bound 25, other 1); with every collection
  evacuating (`SWEEP_FORCE=evacuate`) **197/199**: 8374 evacuations, 197 MB
  moved into 26644 added pages; compactions try-hard 2490, quota 3465,
  bound 27; the two failures were policy expectations, not faults:
  `sweep-test`'s stack scenario (expects compactions; the inherited force
  made every decision a sweep) and `evacuate-test`'s policy scenario
  (expects sweeps). Both tests now clear the force for the scenarios that
  check the policy (commits b4aaf1cea, 0440babb9: `pipe.fork` refuses an
  empty value, so the force is set to `none`).
- **The whole host ctest suite** (as `verified/check.sh --only
  rust-gc-all`: `-LE flaky`, `udp-reuse-port` left out, test assets built
  first) on `build/host` (`TOIT_SANDBOX_RUST_GC`, `_SWEEP`, `_EVACUATE`,
  release) with `TOIT_SANDBOX_GC=rust-evacuate-all`, verify mode,
  `SWEEP_FORCE=evacuate` (every collection the rules leave to the size and
  waste rules evacuates), `SWEEP_MIN_KB=0`, `-j 4`: **1301 of 1303** in the
  first run; the two others were `sweep-test` and `evacuate-test`, whose
  first fix set the force to an empty value, which `pipe.fork` refuses
  (`INVALID_ARGUMENT`, no collector involved); with 0440babb9 both pass in
  the same mode: **1303/1303**. 1161 process summaries: 53891
  evacuations, 836 MB moved into 170568 added target pages; compactions:
  try-hard 3620, quota 10982, bound 27, other 4; no verify finding
  (`logs/ctest-full-evacall.log`, `ctest-full-rerun.log`, `sum-full.txt`).

### 9.5 Measurements with the proved code

#### 9.5.0 Method, and a host build defect found on the way

Measurement copy `build/msrc` (git archive of the branch, never committed)
with `scripts/measure-glue.pl` and `scripts/measure-ticks.pl` applied (the
complete diff: `scripts/measure.diff`): per collector call the user
instructions (perf, `GcStats::instructions`) and thread CPU time, and per
phase of the proved collections ticks between check, trace, sweep, copy,
update and the rest (roots, nodes, seal); the C++ old-space collection's
phases (`CPH`), `TOIT_GC_FORCE=c` for the C++ compaction; the number of
holes in the page table (address span in pages minus pages). Host build
`TOIT_SANDBOX_RUST_GC`, `_SWEEP`, `_EVACUATE`, `TOIT_SANDBOX_GC_PROTOTYPES`
(release; the host features: 1024-entry mark stack, page guess and shift,
fused slide). Workloads `gc-tail-nursery/progs/trusted-load.toit` large 8 /
32 / 128, mixed 32 / 128, hog 3; modes `gen` (C++ generational), `genc`
(every C++ old-space collection a compaction), `rust` (proved compaction
every time), `sweep` (`rust-sweep-all`, its policy), `evac`
(`rust-evacuate-all`, the policy of 9.2). 5 runs per mode and workload
(7 for `evac`), per run the median over the collections at >= 90 % of the
run's largest live size, then the median over the runs (`scripts/
measure.sh`, `summarize.awk`, `aggregate.awk`; logs `logs/m1`-`m3`,
`logs/runs.txt`, `logs/aggregate.txt`). **Load average 26-53 on 32
hardware threads** (no idle core; CPUs 14 and 15, one stream each):
instructions are the primary metric, thread CPU times are noisy.

**Instructions are not a pure function of the policy path.** The page
guess (`pguess`) hits only for pages before the first hole of the page
table, so the counts depend on where the system put the pages: hog's
sweeps take 880.5 or 1081.6 Minstr from run to run in either mode,
mixed 32's and mixed 128's evacuation runs take two values; hence the
repeated runs.

**Defect found: the collector's host code depended on Cargo's codegen-unit
partition.** The first measurement showed every proved collection 18-55 %
more expensive than the same code measured in stages S1-E2 (a sweep 47
instead of 31 Minstr at 6.6 MB live, the compaction 112 instead of 96):
with the evacuating entry linked, `mark::scan_obj` was out of line (the
symbol tables of the two builds differ in exactly such functions). Fixed
on the host side only: `[profile.release.package.toit_gc] codegen-units =
1` in `verified/vmverify/staticlib/Cargo.toml` (commit edd9e8081). After
it: sweep 30.7, compaction 96.4 Minstr, as in SWEEP.md 9.5.1 and PAUSE.md
8.2. The device profile has one codegen unit and LTO already; the device
staticlib is unchanged (9.9).

#### 9.5.1 Per collection [measured]

Million instructions / thread CPU ms, medians (live MB in parentheses):

| workload | sweep (sweep mode) | sweep (evac mode) | evacuation [trace / sweep / copy / update] | proved compaction | C++ compaction | C++ mark-sweep | evacuation / C++ compaction |
|---|---:|---:|---|---:|---:|---:|---:|
| large 8 (6.6) | 30.7 / 10.2 | 38.4 / 10.1 | 59.0 / 12.9 [28.6 / 10.2 / 1.1 / 19.1] | 96.4 / 15.7 | 80.4 / 10.0 | 36.2 / 5.7 | 0.73 (1.29) |
| large 32 (26.4) | 124.0 / 37.0 | 139.0 / 39.9 | 192.0 / 48.1 [80.2 / 42.9 / 9.5 / 59.3] | 385.3 / 63.6 | 323.5 / 49.2 | 86.5 / 14.1 | 0.59 (0.98) |
| large 128 (105.6) | 505.8 / 150.6 | 719.2 / 174.4 | 798.3 / 186.6 [320.8 / 180.1 / 60.9 / 236.4] | 1542.2 / 255.7 | 1288.7 / 197.7 | 346.4 / 59.3 | 0.62 (0.94) |
| mixed 32 (19.4) | 105.2 / 15.2 | 124.5 / 17.4 | 181.8 / 32.7 [84.1 / 23.4 / 9.9 / 67.6] | 297.2 / 35.3 | 221.9 / 36.7 | 76.2 / 19.8 | 0.82 (0.89) |
| mixed 128 (77.3) | 414.4 / 63.9 | 610.9 / 85.5 | 767.4 / 131.7 [351.4 / 92.5 / 34.5 / 288.9] | 1229.1 / 132.0 | 882.4 / 94.6 | 72.6 / 12.4 | 0.87 (1.39) |
| hog 3 (139) | 1081.6 / 161.4 | 1081.6 / 167.3 | (none: no waste) | 2348 / 272 | 305.6 / 67.3 | 129.5 / 39.6 | - |

(Ratios: instructions, thread CPU in parentheses; the root, node and seal
phase below 0.05 M everywhere. The evacuation moved a median 36 k / 298 k /
1.91 M / 423 k / 1.48 M words into 14 / 96 / 686 / 132 / 512 added
pages.) The evacuation's phases are the prototype's (3.3: trace 79.3 / 317.3,
copy 10.6 / 74.7, update 64.1 / 255.3 at large 32 / 128): **the proved
code costs what the prototype did**.

**Finding: sweeps cost more in the evacuate mode than in the sweep mode**
(+12 % at large 32, +42 % at large 128, +18-47 % on mixed), all of it in
the trace. The page table of those sweeps has holes (median 188 of 4228
pages at large 128, 24 of 271 at large 8, 3-10 on mixed), the sweep mode's
none, and the evacuations' none or few: an evacuation frees its evacuated
pages, the mutator then takes fewer new pages before the next collection
than were freed, and the page guess misses (binary search) for every page
after the first hole; the next evacuation's target pages refill the holes
(the system returns the freed addresses). The guess's design assumption
(SWEEP.md 8.2: "contiguous pages") does not hold after an evacuation. Not
fixed here (a page table not relying on contiguity needs the C++ to hand
over storage: a derivation clause, i.e. a trusted addition; or the glue
could keep freed evacuated pages for the next allocations); it costs total
GC work, not the longest pause (the longest is an evacuation, whose table
has no holes).

*Update (LOOKUP.md, branch gc/page-lookup):* measured per lookup, the
holes explain roughly half of the penalty in instructions (large 128: 2.2
M of an evacuate-mode sweep's 7.0 M lookups searched, about 9 iterations
each); and a second cost was hidden in both modes: words outside every
from-space page (above the last or below the first: 17-28 % of the
lookups on mixed, 91 % on hog) searched the whole table to find nothing.
The variation by layout remains (hog: two values per mode either way, see
LOOKUP.md section 5). The host feature
`page-bracket` (proved, no new input) handles both; results in LOOKUP.md
section 5.

*Correction (2026-12-15, TIME.md, branch gc/time-study):* the "C++
mark-sweep" column of 9.5.1 is the largest of the C++ collector's
growth-phase mark-sweeps (6.6 / 15.9 / 63.7 / 15.8 / 15.8 MB live), not a
mark-sweep of the row's live size; at the row's size the C++ collector
compacts. At equal live size a forced C++ mark-sweep costs 36.2 / 147.0 /
580.5 / 98.0 / 386.4 Minstr (20.0 / 56.0 / 309.5 / 66.2 / 262.2 Mcycles),
about what the proved sweep costs (0.85-0.93x in instructions). The
longest-pause ratios (against the C++ longest, its compaction) and 9.5.2's
total GC in instructions (scavenges included) stand. TIME.md sections 2-3.


#### 9.5.2 Per run: the policy's longest pause, total work, waste, peak pages [measured]

| workload | mode | sweeps / evacuations / compactions | longest Minstr (x C++ longest) | longest thread CPU ms | GC Minstr | waste | peak pages |
|---|---|---|---:|---:|---:|---:|---:|
| large 8 | C++ gen | 9 old-space (1 compacting) | 36.4 | 5.7 | 302 | - | 273 |
| | sweep | 65 / 0 / 21 | 101.8 (2.80) | 17.2 | 2377 | 7.0 % | 315 |
| | evac | 54 / 22 / 14 | **59.4 (1.63)** | 15.3 | 3043 | 2.3 % | 338 |
| large 32 | C++ gen | 11 (2) | 324.4 | 44.9 | 1477 | - | 1065 |
| | sweep | 31 / 0 / 21 | 407.1 (1.25) | 64.2 | 4070 | 7.8 % | 1241 |
| | evac | 22 / 20 / 12 | **203.0 (0.63)** | 54.2 | 4350 | 2.5 % | 1270 |
| large 128 | C++ gen | 13 (2) | 1289.8 | 203.6 | 7016 | - | 4097 |
| | sweep | 26 / 0 / 21 | 1625.1 (1.26) | 252.0 | 9749 | 11.3 % | 4943 |
| | evac | 16 / 21 / 11 | **838.6 (0.65)** | 215.9 | 10173 | 0.0 % | 5177 |
| mixed 32 | C++ gen | 13 (4) | 222.3 | 45.4 | 2314 | - | 1249 |
| | sweep | 35 / 0 / 17 | 312.9 (1.41) | 46.9 | 3460 | 2.8 % | 917 |
| | evac | 29 / 13 / 12 | **186.1 (0.84)**, runs 175.4-186.1 | 38.0 | 3975 | 1.6 % | 949 |
| mixed 128 | C++ gen | 13 (4) | 883.2 | 120.0 | 6280 | - | 4049 |
| | sweep | 26 / 0 / 17 | 1222.4 (1.38) | 192.2 | 7010 | 1.7 % | 3491 |
| | evac | 17 / 16 / 11 | **778.8 (0.88)**, runs 727.3-778.8 | 154.5 | 8762 | 1.6 % | 3655 |
| hog 3 | C++ gen | 17 (5) | 360.5 | 85.9 | 14364 | - | 8177 |
| | sweep, evac | 47 / 0 / 11 (no evacuation) | 897.3 or 1099.7 by run (2.5-3.1) | 167-175 | 11316-13793 | 0.0 % | 5666 |

(The compactions of `sweep`'s rows: 21 / 21 / 21 / 17 / 17 by the waste
trigger and the minimum size; `evac`'s are all below the minimum size while
the heap grows through 1 MB, 0.1-0.2 M each: no evacuation-mode run
compacted for waste. The proved compaction every time, `rust`, for
comparison: longest 96.5 / 385.6 / 1543.3 / 297.4 / 1229.8 / 2372.8 Minstr.)

Reading:
1. **The longest pause is an evacuation**, 0.63 / 0.65 / 0.84 / 0.88x the
   C++ collector's longest at large 32 / large 128 / mixed 32 / mixed 128
   in instructions (E2's prototype: 0.64 / 0.67 / 0.86 / 0.90); in thread
   CPU 1.21 / 1.06 / 0.84 / 1.29x the C++ longest of other runs (noisy:
   load 38-53).
2. **Total GC work** +7 / +4 / +15 / +25 % over the sweep policy (the
   evacuations' update passes and the holes' trace penalty), 1.7-2.9x the
   C++ generational collector's (whose scavenges are cheap; every proved
   collection here is a full one).
3. **Waste** 0-2.5 % at >= 90 % live (sweep policy 1.7-11.3 %); **peak
   pages** +4 / +2 / +5 / +3 / +5 % over the sweep policy (large 8 / 32 /
   128, mixed 32 / 128); against the C++ +24 / +19 / +26 % on large, -24 /
   -10 % on mixed.
4. **hog** never evacuates (no waste): identical to the sweep policy.

#### 9.5.3 Verdict against PAUSE.md 6.3 (P3), with the proved code

1. *"Stop if its pause exceeds 0.9x the C++ compaction in instructions at
   26-106 MB live"*: per evacuation 0.59 / 0.62 / 0.82 / 0.87 (mixed 32 is
   19.4 MB live, below the range); the longest collection of every run
   0.63 / 0.65 / 0.79-0.84 / 0.82-0.88: **met on every workload in every
   run** (E2's prototype had mixed 128 at 0.90).
2. *"The waste after evacuation reaches the trigger again within 3 full
   collections"*: the trigger is 1/32 by design (`etd32`), so it does at
   large 128 and large 32: the sequence at >= 90 % live is
   `eseseeseseesese` (large 128: an evacuation every 1-2 collections, 8
   back to back of 21 in the run) and `eessessess...` (large 32); on mixed
   every 5-6 (128) and 13 (32) collections, at large 8 every 4-5. **Missed
   literally at large 32 / 128**, as in section 5 for `etd32`; the
   criterion's intent (no back-to-back full work) holds in cost: each
   evacuation costs 0.59-0.62x a C++ compaction, the total work is +4-7 %
   over the sweep policy on the large heaps, and no compaction follows.
3. *"The result cannot be stated as `ip_collected` with `tn = nf`"*: it is
   (`ev_done`, `evbridge2::lemma_ev_spec`), proved in E4.

**GO stands**, now on the proved code, with the caveats: criterion 2 in
its literal form; thread CPU not measured on a quiet machine; the trace
penalty of holes in the evacuate mode's sweeps (9.5.1).

#### 9.5.4 The small heap (6.6 MB live, large 8): 1.63x, made of what

The C++ collector's longest there is not a compaction but an old-space
mark-sweep (36.2 Minstr; it compacts 1 of 9 old-space collections, its
compaction costs 80.4). The policy's longest is an evacuation, 59.4 =
trace 28.6 + sweep 10.2 + copy 1.1 + update 19.1. Against the C++
mark-sweep: (a) **the update pass, 19.1** (one walk over every live
object: the price of moving anything; E6's fused sweep and update would
remove the second walk's bitmap and header work, roughly half of it); (b)
**the trace's hole penalty, about 8** (the evacuations' trace at large 8
is 28.6 with 5 holes against about 20 in the sweep mode's sweeps without
holes); (c) the sweep, 10.2, against the C++'s sweep of mark words
(SWEEP.md 1.2: the proved marker sets start bits only). A policy change
does not close it: (i) no evacuation below some size leaves the waste
to the sweep policy's compaction (101.8 Minstr, 2.8x) or, without any
waste rule, to growth (SWEEP.md 9.5.1 `sweep-nw`: longest 42 Minstr,
1.15x, but 43 % waste and +56 % peak pages); (ii) evacuating less often
does not shorten an evacuation (trace + sweep + update are per heap, the
copy is 2 %); (iii) evacuating more often (every sweep) gives 1.35x
(3.4: 49.1 Minstr) at +38 % total work. The floor at this size is the
sweep (30.7, 0.85x C++ in the sweep mode; 38.4 with holes); getting the
longest pause to it needs a cheaper evacuation (E6: fused sweep and
update; a page lookup without the contiguity assumption), not a policy.

#### 9.5.5 The proof gaps' code (8.9) and the measurements

The measurements ran before 8.9 was merged (a6ab28767). 8.9 changes two
things in the executable code: no update pass when 0 words moved, and the
selection tests a page's live words instead of its top. None of the 644
measured evacuations moved 0 words (`grep moved=0` over `logs/m1`, `m2`),
and on a heap the sweep produces a page with live words has a non-zero top
and conversely, so the measured paths are the merged code's. After the
merge: the sandbox ctests with every collection evacuating, verify mode,
**199/199** (9093 evacuations, 172 MB moved into 28995 added pages;
compactions try-hard 2437, quota 3465, bound 27, other 1;
`logs/ctest-sandbox-merged.log`), `evacuate-refusal-test` again
(`logs/evacuate-refusal-test-2.log`).

### 9.6 Model checker (ESBMC)

Harness `verified/cxx/harness/gc_rebuild.cc`, evacuation mode (compiled
with `-DTOIT_SANDBOX_RUST_GC_EVACUATE` on top of the sweep's define;
merged from `gc/evacuate-e5-mc`, e4f478b98 and 170647d76). Real glue code
extracted from src/ (`mc-mutants/gc-rebuild.sh`: `add_targets`,
`rust_evac_room`, the evacuation branch of `SandboxRustCollector::collect`,
`apply_sweep`, `rust_sweep_decide` with `SWEEP_EVAC`, the record in
`TwoSpaceHeap::collect`; `Process::sandbox_heap_room` real, the system's
free bytes falling by a page per page taken). `CXXV_EVAC_ONLY` ends every
path the policy did not decide to evacuate after its policy check (those
paths are the sweep and compacting jobs'). The collector is a stub
constrained by exactly what Verus gives, each `__ESBMC_assume` citing its
item: `r == 0` (nothing written: `collect_ev`'s `None`) or `r - 1 <= nf *
(pw - 1)` (`entry::collect_evacuate`, `collect_ev`); tops `<= pw - 1`, 0
anywhere (`ev_pages`: evacuated 0, targets `1 ..= pw - 1`, others `swept`);
a first line word `TG_MARK` or anything else, `TG_MARK` only with a top
`>= 1` (`collect_ev`'s `kword` equivalence, `ev_pages`); roots and node
words any values; the live words NOT bounded by the tops' sum (the job was
written before 8.9 was merged, so the glue's `FATAL` path is explored;
8.9 now proves it unreachable); other line words and mark bits scratch.
The target pages: `allocate_chunk` gives a free page slot or nothing, any
quota, floor, external memory, table reservation outcome, verify switch.
ESBMC loses the provenance of the line words, so the extraction renames
the `TG_MARK` load to a harness function that checks the address it reads.

Property groups: the sweep mode's (results, pages, window, accounting,
failure) after an evacuation, and **nodes** (the node words handed to
`rust_gc_apply_verdicts` are the collector's), **admit** (pages added only
for an evacuation and before the call, each only while `rust_evac_room`
leaves a page and with tables reserved for it, never more than reserved;
the quota and the growth mark hold after the additions when they held
before), **waste**, **moved** (the sum of the `TG_MARK` pages' tops into
`rust_evac_last_words_`), **policy** (never on try-hard, for another
process, at a bound the bound rule keeps for the heap (every bound for a
sandboxed heap), at the quota or outside an evacuate mode; never right
after a refused page; unless forced, only above the minimum size and with
the room test; since the bound rule, in force since 2026-12-19 by
independent review, `review-bound-rule/`: these verdicts below are of the
policy before it).

**Verdicts** (ESBMC 8.6, Bitwuzla; load 20-67):

| job | configuration | verdict | CPU | memory |
|---|---|---|---:|---:|
| `gc-rebuild-evac/ILP32` | one page, one root, one node, no free page slot (a target page can be asked for and refused, not had) | 1764 properties passed | 566 s (603 s) | 2.8 GB |
| `gc-rebuild-evac/LP64` | the same | 1763 properties passed | 1848 s | 7.1 GB |
| mutants `-roots`, `-nodes`, `-pages`, `-admit` (room test), `-waste`, `-moved`, `-policy` (room test dropped), ILP32 | the same | each violates exactly its group (results, nodes, pages, admit, waste, moved, policy) | 148-325 s | 2.8-3.3 GB |
| `gc-rebuild-evac-target` (one page and one free slot: a target page added) and `gc-rebuild-evac-two` (two pages), both widths | | no verdict when this table was made (the target job had none at 600 s CPU); the detached chain (below) then passed all four: 9.8 (a); on the later harness: 9.8 (e) | | |

`-roots` mutates the write-back line the sweep shares; each job kills it
on its own path. The try-hard exclusion is covered by
`gc-rebuild-sweep-hard` (a first evacuation policy mutant that dropped it
broke two properties non-deterministically). **The 150 s fast tier is not
met**: the smallest configuration takes 520-600 s CPU on this machine (4
kB pages 502 s, no pointer checks 429 s, tables that never grow 501 s,
one top partition 396 s; Boolector and Z3 slower), against 334 s for
`gc-rebuild-sweep/ILP32` and 223 s for `gc-rebuild/ILP32`; the whole
evacuation family is in the slow tier (`model-check-jobs.sh`). Decision
for the lead: keep it there, or put the one-page job and its mutants in
the fast tier with an 8 GB cap as the sweep job is.

**The existing families on this glue** (the lead's request): the
compacting mutant `gc-rebuild-roots` did not apply (its text matched the
write-back line of the compacting and of the sweep/evacuation branch: the
sweep stage's defect); fixed (c72600261: the text includes the compacting
branch's comment line); all 29 `gc-rebuild-*` mutants now apply exactly
once. Fast family: `gc-rebuild-empty/ILP32` (and `-abi`, `-esp32`),
`gc-rebuild/ILP32` (and `-abi`), `gc-rebuild-sweep/ILP32` pass; mutants
empty-sentinel (ILP32, ILP32-esp32, LP64), roots (killed on the compacting
path), skip, closed, window (ILP32, ILP32-esp32), sweep-window, -waste,
-sentinel, -hard, -live, -roots, -keep each violate exactly their
property; `gc-rebuild-empty/LP64` **no verdict** twice (out of CPU time at
690 s and 717 s, load 24-67; the main checkout's gate run at 14:00 had the
same; its formula is unchanged, 5560 VCCs). `gc-nodes` LP64 and ILP32 pass;
mutants keep (both widths), verdict, free, delete, lists, queue, order each
violate their property.

**Detached**: `opentoit-sandbox-artifacts/gc-evacuate/e5/scripts/
mc-chain-evac.sh` (setsid nohup, one job at a time, work directory
`build/acxx-evac-slow` of the model-checker agent's worktree): log
`opentoit-sandbox-artifacts/gc-evacuate/e5/logs/mc-evac.log`, marker
`MC-EVAC-E5-DONE` on its last line; `gc-rebuild-evac/LP64` done (above),
then `gc-rebuild-evac-target` ILP32, `-two` ILP32, `-target` LP64, `-two`
LP64 (timeouts up to 43200 s).

**Guards**: `mc-pitfall-check.sh`, `device-mc-check.sh` (entries "hosts
only" for `gc-rebuild-evac`, `-target`, `-two`), `counter-access-check.sh`
(71 accesses, all listed; new configuration `host-rgc-evac`; `add_targets`
listed as a writer of the page list and its call from `collect`) and
`render.sh --check` pass; the verification epoch is unchanged (e9d0cdb2,
`cmake -DMODE=check`), no update needed (logs `guard-*.log`).

### 9.7 Proof gaps

Section 8.9: `lw <= stops(tup)` for the evacuation (`evst::collect_ev`
ensures it exactly as `collect_sw` does), and `ev`, `tg` empty and nothing
written when 0 words moved (the update pass is skipped). 858 verified in
each of the four configurations.

### 9.8 `sandbox_gc_sweep_verdicts` extended to the evacuating collection (in force 2026-12-19 to 2026-12-26; not in force since: the evacuation was removed)

**In force since 2026-12-19 by independent review** (the owner's decision
of 2026-12-19: trusted texts go into force after an independent critical
review instead of his approval; reports under `opentoit-sandbox-artifacts/`:
`trusted-review-evacuate/`, `review-consolidated-3/`,
`review-pending-edits/`, `review-in-force/`, for the bound rule's sentences `review-bound-rule/`; the trusted heaps' evacuation margin of
PENDING-EDITS item 2 kept). It extends SWEEP.md 6.1 (in force as well); 6.1 keeps governing the heap's
sweeps, `sandbox_gc_verdicts` its compactions.

**Scope.** A VM built with CMake TOIT_SANDBOX_RUST_GC_EVACUATE (hosts
only: `verified/CMakeLists.txt` enables it only with
TOIT_SANDBOX_RUST_GC_SWEEP and not for embedded builds; there is no
Kconfig for it; default off; the experimental device build
`TOIT_SANDBOX_RUST_GC_EXPERIMENT` is outside this text's scope); a
heap selected by `TOIT_SANDBOX_GC=rust-evacuate` (untrusted processes) or
`rust-evacuate-all` (every format-2 process: trusted ones as for
`rust-inplace-all`, outside the sandbox guarantee); a full collection that
the policy (`TwoSpaceHeap::rust_sweep_decide`, reason `SWEEP_EVAC`) decided
to evacuate, made by `toit_gc_collect_evacuate` (`entry::collect_evacuate`)
with the tables the compacting entry gets, built by the same code, after
the target pages of (E0). Not combined with the tail-nursery modes (the
evacuate modes are sweep modes: `enable_copying_gc`'s `FATAL` applies).
Combined with the proved minor collection only in the
`rust-minor-evacuate[-all]` selections, as SWEEP.md 6.1 says for the
sweep (GENSWEEP.md 7.1 items 4, 5 and 7).

> `requires`: a collection of the heap of a process selected as above by
> `toit_gc_collect_evacuate`, under the heap's lock with the process not
> running; the call returned `r`, and the tables hold the new tops
> `tused[0..nf)` (one per page of the table, the pages of (E0) included,
> any of them 0), the root values and the nodes' key and lambda words as
> the collector wrote them, the verdicts in word 3 of every node, and in
> the first line word of every page what the collector wrote there.
>
> `ensures`:
> **(E0, before the call)** The glue added pages to the heap's page list
> only after the tables for its `nf` pages were had (otherwise the
> collection was skipped, the heap unchanged), only as many as it then
> reserved the tables for (none if that reservation failed), and at most
> `want` of them: while no evacuation of the heap since its last
> compaction has moved a word, ceil(nf/4); otherwise 1.25 times the words
> the last one that moved any moved, in pages of `pw - 1` words, plus 2;
> never more than ceil(nf/4) + 2. Each is a page of `TOIT_PAGE_SIZE`
> bytes, for a trusted heap from the trusted heaps' page pool if it holds
> one (not in the pool's reserve mode), otherwise from
> `ObjectMemory::allocate_chunk`, taken only while
> `TwoSpaceHeap::rust_evac_room()` was at least a page: if the heap has a
> quota (`max_heap_size != 0`), at most the quota less the heap's pages and
> external memory (as `ObjectHeap::reserved_heap_bytes`; without a quota no
> quota bound), and, when a sandbox heap floor is configured
> (`Process::sandbox_heap_floor() > 0`), for every process (sandboxed or
> trusted) at most the system heap's free bytes above the growth mark less
> the start bytes, 0 if that is negative. The room above the mark is
> `Process::sandbox_heap_room()` for a sandboxed process. For a trusted
> process it is the same quantity, `system_free_bytes() - (floor +
> headroom)`, computed by `rust_evac_room`. Each is less
> `Process::sandbox_start_bytes()`.
> It wrote a sentinel at each one's start and nothing else into it. The
> pages are on the heap's page list, so counted by `Space::size` and the
> quota, from their addition until (S3).
> **(S1)** as 6.1's (S1): every root value written back into the slot it
> was read from; the values may be new addresses.
> **(S2)** as 6.1's (S2), unchanged; the key and lambda words KEEP and
> QUEUE write back may be new addresses.
> **(S3)** as 6.1's (S3), over the table's pages including those of (E0):
> the VM stopped if `r == 0`, if a top is `>= pw`, or if `r - 1` exceeds
> the sum of the tops; otherwise the page list is exactly the pages with a
> non-zero top in table order with sentinels at their tops, then at most
> one page of top 0 as 6.1 says (an evacuated page or an unused added page
> may be that page; an unused added page normally is, `keep_spare_page`),
> every other page freed once (to the page pool when the collection
> retains).
> **(S4)** as 6.1's (S4), unchanged.
> **(S5)** as 6.1's (S5), except that `Space::size` is at most the `nf`
> pages of the table, which are the heap's pages before the collection
> plus those of (E0): it can exceed the pages before the collection (an
> unused added page kept as the spare page); for a heap with a quota the
> pages kept and the external memory before the collection are then within
> the quota (each added page was admitted against it, (E0)). In addition
> the words moved, the sum of `tused[i]` over the pages whose first line
> word is `0xfffffffe` (`TG_MARK`) and whose top is below `pw`, read after
> the call and before anything else writes the line words, become the
> heap's `rust_evac_last_words_` if they are not 0 (read only by (E0)'s
> `want`); a compaction of the heap sets it to 0.
> **(S6)** as 6.1's (S6), unchanged; the line words are the collector's
> scratch: outside the verify mode the glue reads each page's first line
> word once (S5) (the verify mode reads them twice more, `verify_sweep`,
> still before anything writes them: sentinels and verdicts do not touch
> them, and clearing the mark bits clears mark bits only), and no line
> word is relied on across collections.

**What backs each clause** (tags as in 6.1; *model-checked* names only
jobs with a verdict, with the commit they ran on). The harness is
`gc_rebuild.cc` in its evacuation mode (9.6); its configurations, each a
heap of one root and one VM node:
- **[1p0]** one page, no free page slot (`gc-rebuild-evac`): a target page
  asked for and refused, never had;
- **[1p1]** one page, one free slot (`-evac-target`): a target page added
  (the table of two pages: an evacuated page, a target page, the spare
  page or a freed page beside a kept one);
- **[2p1]** two pages, one free slot (`-evac-two`): a page of top 0 between
  kept ones, two kept pages in order, a target page between the heap's two
  pages in address order (the slots are any of the three, in any list
  order);
- **[1p2]** one page, two free slots (`-evac-slots`, ILP32 only): two
  target pages, so that `want` can be exceeded.

Verdicts: **(a)** at e4f478b98 (stage E5's harness and glue: before this
round's properties, the margin, the cap on `want` and the page pool):
[1p0] ILP32 1764 and LP64 1763 properties passed; [1p1] ILP32 1764, LP64
1763 (8294 s, 10.3 GB); [2p1] ILP32 1767, LP64 1766 (26904 s, 15.9 GB);
the mutants `-roots`, `-nodes`, `-pages`, `-admit`, `-waste`, `-moved`,
`-policy` at ILP32 [1p0], each violating exactly its property. **(b)** At
bb84c1a70 (this round's harness and glue, the review's findings B1, B2,
B5, B7), so far: [1p0] ILP32 1797 properties passed (586 s, 3.2 GB) and [1p1] ILP32 1797 passed (2110 s, 4.9 GB), both with every property of (b); [1p0] and [1p1] at LP64, [2p1] at both widths, [1p2], the mutants of (b) and the older mutants on (b)'s harness had no verdict at that commit (9.11); (e) has them. Where (b) has none, a tag names (a) only, for the groups (a)'s harness had; the properties new in (b) are tagged *model-checked* only with a (b) or (e) verdict. (c) At `gc/consolidated-fixes` 6ae5f8189 (`rust_evac_room` and `gc_rebuild.cc` changed: the trusted margin): no `gc-rebuild*` slow job had run. The verdicts of (a) and (b) are of the code before; the admission property for trusted heaps had none before (e). (d) At entry into force (2026-12-19, branch `integrate/collectors`, the code of 6ae5f8189 and d47f4ebe4): the fast tier's `heap-quota-rust-evac-step` (LP64, ILP32, ILP32-4k), its finding `-evac-slack` and mutant `-evac-trusted-limit` (0 of 512 properties failed at LP64, ILP32 and ILP32-4k; the finding fails as it must, "the heap stays within its quota"; the mutant violates "the limits stay within the quota") (no `gc-rebuild-evac*` entry is in the fast tier); no slow `gc-rebuild-evac*` job had a verdict on that code then. (e) The slow-tier run of 2026-12-20 and 2026-12-21 on 93a24ebd6 (all of (b)'s properties, the trusted margin and the bound rule's policy): [1p0] `gc-rebuild-evac` 0 of 1813 properties failed at ILP32, 0 of 1812 at LP64; [1p1] `-evac-target` 0 of 1813 and 0 of 1812; [2p1] `-evac-two` 0 of 1816 and 0 of 1815; [1p2] `-evac-slots` ILP32 0 of 1813; the mutants `-roots`, `-nodes`, `-pages`, `-admit`, `-waste`, `-moved`, `-policy`, `-sentinel`, `-margin`, `-slots-want`, `-external`, `-trusted-margin`, `-nopage` and `-nopage-forced` (ILP32) each violate their property. (e) has a verdict for every `gc-rebuild-evac*` configuration and mutant that a tag below names with (a) or (b).

| clause | backing |
|---|---|
| requires | *proved*: `entry::collect_evacuate` ensures `r == 0 \|\| 1 <= r <= nf * pw`; `r == 0` is checked (`FATAL`). |
| E0 | *Model-checked*, group "admit": no page is asked for unless the evacuation was decided, and only before the call; each page only while `rust_evac_room` leaves a page and with the tables reserved for it; a refused page ends the additions and skips nothing; never more pages than the tables were reserved for; the heap within its quota and a sandboxed heap's system above the growth mark plus the start bytes after the additions when they were before (a) (since 6ae5f8189 with a floor configured every heap's, trusted ones too: (e); mutant `gc-rebuild-evac-trusted-margin`): [1p0] and [1p1], [2p1] both widths; mutant `-admit` (the room test dropped). New in (b): the page pool only for a trusted heap outside its reserve mode; each target page on the page list (so in `Space::size`) with a sentinel at its start and nothing else written to it before the call; at most `want` pages (a quarter of the pages, rounded up, while nothing was moved; never more than a quarter plus 2: exceedable only in [1p2]); the start bytes kept above the growth mark; mutants `-sentinel`, `-margin` [1p1] and `-slots-want` [1p2], ILP32: (e), the mutants killed. *Reviewed*: `want`'s formula after an evacuation that moved words (the property checks its cap and the case "nothing moved" only); the floor's room is read per page and is racy against other processes' allocations as every page admission is (the model has one process). *Tested*: verify mode checks the quota after the additions (`add_targets`, every run of 9.4); `evacuate-test`'s floor scenario (the heap with its target pages within the system heap less the growth mark less the start bytes: 64 pages of 2 MB at most, against 91 pages with 0 start bytes) and its page-pool run; `evacuate-refusal-test` and the quota scenario add target pages near the quota. |
| S1 | *proved*: the values written back are the survivors' new addresses (`evst::ev_done`'s `ip_collected` with `update::roots_upd` under `naddr(pl)`, from `evupdate::ev_update_roots`; the whole collection a spec collection: `evbridge2::lemma_ev_spec`). *Tested*: verify mode (every root the start of a kept object). *Model-checked*, group "results" (each root slot holds the value the stub wrote): (a) [1p0], [1p1], [2p1] both widths; mutant `-roots`. |
| S2 | *proved*: the verdicts and written words are `fin_done`'s for the evacuation's state (`evupdate::ev_update_nodes`, `icollect::lemma_fate_ip`). *Reviewed*: FREE's address and size read before the call (`rust_gc_fill_nodes`, shared). *Model-checked*, group "nodes" (`rust_gc_apply_verdicts`, a stub, called once, after the roots, with the node words the stub wrote): (a) [1p0], [1p1], [2p1] both widths; mutant `-nodes`. What that function does with each verdict: the approved `gc-nodes*` jobs. |
| S3 | *Run-time checked*: the three `FATAL`s; *proved* never to fire for a top (`evst::ev_pages`: target tops in `1 ..= pw - 1`, the others `swept`, `e <= pw - 1`) and for the live words (8.9: `collect_ev` ensures `lw <= stops(tup)`). *Proved, composed by reading* (no single lemma states it): every live reference of the result points below the top of a page with a non-zero top (`ev_done`'s `ip_collected`, `ev_pages`: the evacuated pages' tops are 0 and no destination lies on them, `evplace::ev_ok`), so freeing the pages of top 0 frees no live object. *Model-checked*, group "pages" (the list is the pages with a non-zero top in table order, then the first of top 0 if kept: an evacuated page or an unused target page; sentinels; every other page freed or pooled exactly once; the live-words `FATAL`): (a) [1p0], [1p1], [2p1] both widths; mutant `-pages`; the `FATAL` on a top `>= pw` only in (b), whose stub no longer assumes the tops below `pw` (in (a) it was assumed away, as `ev_pages` proves; the sweep jobs reach it through the shared `apply_sweep`): (e), [1p0], [1p1], [2p1] both widths. *Tested*: verify mode (no reference into a page of top 0; the list's pages walked to their tops) in every run of 9.4. |
| S4 | *proved*: the pages after the evacuation are tiled up to their tops (`evst::lemma_ev_tiled`: kept pages swept, target pages dense, evacuated pages empty), so bumping from a top keeps them tiled. *Model-checked*, group "window": (a) [1p0], [1p1], [2p1] both widths (the window in a spare page beside kept pages, the reopenable tail, `copying_pages_since_gc_`). "Nothing is allocated below a kept top" (`copying_allocate_slow`, 6.1): *model-checked*, bounded, for one allocation step (`heap-quota-swept-comb-grow`, the build with sweep, evacuation and generations); *reviewed* beyond. |
| S5 | *proved*: `lw == tlive` and `lw <= stops` (the waste is not negative); the pages whose first line word is `TG_MARK` are exactly the target pages (`collect_ev` ensures `kword == TG_MARK <==> tg.contains(p)`), each dense with copies up to its top (`ev_pages`: `tdense`). *Model-checked*, groups "accounting" (`Space::size` is the kept pages and the spare page, at most the table's pages), "waste" and "moved": (a) [1p0], [1p1], [2p1] both widths; mutants `-waste`, `-moved`. New in (b), group "quota": for a heap with a quota, the pages kept are at most those before, or with the external memory before the collection within the quota (what H-GC-R's evacuation variant assumes, scope change 5); mutant `-external` [1p2] ILP32 (the room without the external memory; on one free slot it cannot show: the policy compacts when a page more would exceed the quota, so the first target page is within it): (e), the mutant killed; and `heap-quota-rust-evac-step` (LP64, ILP32, ILP32-4k: the heap accounting's inductive step with that variant) with the finding `heap-quota-rust-evac-slack` (the variant a page weaker breaks the bound), at f0be7e59c (the same harness and code as bb84c1a70 for these jobs, with the mutant added): the step 512 properties passed at LP64 (52 s), ILP32 (22 s) and ILP32-4k (25 s), the finding at all three, the mutant `heap-quota-rust-evac-trusted-limit` (the trusted heap's limit not capped by the quota) killed at all three. *Tested*: the cargo test `run_ev` (the targets' tops add up to the words moved); verify mode (targets dense, the sum at most the budget). |
| S6 | unchanged code (`apply_sweep`). *Model-checked*: mark bits cleared on every page of the table: (a) [1p0], [1p1], [2p1] both widths. The line words' reads: *reviewed* (`verify_sweep` is stubbed in the harness). |

**The policy and the heap quota** (not a clause; what "no out-of-memory
regression" may claim for the evacuate modes):
- *Per heap*: every refusal still comes after the retry loops' try-hard
  collection, which compacts (`rust_sweep_decide` returns a compaction on
  try-hard before the waste rule: *reviewed*, as in 6.1; *tested* per
  refusal path: `evacuate-refusal-test`, a try-hard compaction in the trace
  before each refusal). So a heap is refused only right after a compaction
  of itself, holding exactly its live objects; **the refusal step may
  differ from compaction alone's** by page-tail packing: how many live
  objects fit into the quota's pages depends on their address order (each
  page of the compacted heap loses a tail smaller than its next object),
  which the evacuations (copies at the target pages' addresses) and a page
  kept as the spare page change. *Measured* (9.4 and this round): the same
  step on external allocation and stack growth, 2021-2027 against 2026 on
  object allocation, 991-994 against 992 on a received message; the tests
  require 1 %. Stated as a measured property, not a guarantee. The
  evacuation's own pages are not the cause: they are admitted against the
  quota (E0), and after the collection they are gone unless used or kept
  as the spare page (S3).
- *The heap's size* (S5): an evacuation can end with one page more than
  the heap had before (an unused target page kept as the spare page), and
  during the collection the heap holds up to (E0)'s pages more. For a
  heap with a quota both are within the quota (each page admitted against
  it: the heap quota's bound, docs/sandbox-guarantee.md clause 10, holds
  with H-GC-R's evacuation variant, scope change 5). With a floor
  configured, every heap (sandboxed, and trusted in `rust-evacuate-all`)
  also stays within the floor's room less the start bytes at each page's
  admission, pages from the trusted heaps' page pool included: no
  evacuation takes the system below the growth mark plus the start bytes.
  A trusted heap's target pages are also within its quota if it has one. A
  trusted heap with neither a quota nor a floor configured (floor 0: hosts
  by default, the EC618) is bounded only by `want`: at most ceil(nf/4) + 2
  pages per evacuation, `nf` its pages before. It is also bounded by the
  system's memory: a page that can't be had ends the additions. The pages
  are taken from the trusted heaps' page pool first. Below the growth mark
  no heap takes target pages: a sandboxed heap compacts there (a bound;
  so does the system process's heap unless the waste rule counts its
  tails, SWEEP.md 6.1), and a trusted heap, for which the bound rule drops the
  growth mark, finds no room (`rust_evac_room`'s margin, the growth mark
  plus the start bytes, checked before the collection and per page; a
  forced evacuation, `TOIT_SANDBOX_GC_SWEEP_FORCE=evacuate`, then runs
  without target pages). After a page refused to the heap no evacuation
  is chosen. (In force since 2026-12-19 by independent review,
  `review-bound-rule/`.) Trusted heaps stay outside
  the sandbox guarantee, as every trusted heap of the `-all` modes; the
  margin keeps their evacuations from taking what the other processes
  need.
- *Across processes*: as 6.1 (a heap collected for another process
  compacts; a heap not reached keeps its last sweep's fillers), plus a
  difference no compacting or sweeping collection has: **an evacuation
  takes system memory for the length of its collection** (a sandboxed one;
  with a floor configured, a trusted one too) (on hosts the simulated
  system heap, the only kind of system heap with a floor where the option
  exists; it counts the sandboxed heaps only, so on hosts a trusted
  evacuation's pages do not lower it, and the margin stops a trusted
  evacuation only while the sandboxes hold the system near the mark).
  Bound: at most (E0)'s pages, and, with a
  floor configured, never below the growth mark plus the start bytes (the
  margin of `rust_evac_room`, every process): so an evacuation by itself
  never turns an allowed
  sandbox start into a refused one, and while it holds its pages other
  sandboxes still have the start bytes above the growth mark for their
  growth and external allocations; beyond those bytes, another sandbox's
  growth, an external allocation or a start can be refused (or delayed) in
  that window for memory the evacuation holds, and a cross-process
  collection cannot reclaim those pages until the evacuation ends. When
  the margin leaves no room for two pages the policy does not evacuate
  (the sweep's waste rule decides between a sweep and a compaction); with
  room for fewer target pages than `want`, the evacuation evacuates less
  or nothing. *Model-checked*: the start bytes kept (E0, (b)); trusted
  heaps too since 6ae5f8189: `gc-rebuild-evac*`'s admission property,
  mutant `gc-rebuild-evac-trusted-margin` (killed; 9.8 (e)); *tested*:
  `evacuate-test`'s floor scenario
  (sandboxed heaps). The floor's room is read per page and
  is racy against other processes' allocations, as every page admission
  is (on hosts at most one uncounted page per admitting process).
- *Stack slack*: as 6.1 (an evacuation shrinks no stack:
  `sweepst::lemma_no_shrink`, used by `evupdate`'s `lemma_dwords_slid`;
  an evacuated stack is copied whole).

**Not covered.** Heaps of more pages, added pages, roots or nodes than the
jobs' (*reviewed*): more than two heap pages or one target page at either
width, except one heap page with two target pages at ILP32 ([1p2]); every
clause and property where the tags name no verdict; devices (the CMake
option does not exist there, 9.9; the experimental device build, Kconfig
`TOIT_SANDBOX_RUST_GC_EXPERIMENT`, is outside this text's scope); the
knobs beyond the jobs' symbolic values;
the diagnostics and the trace; allocation after the collection
(`copying_allocate_slow`, *model-checked*, bounded, in
`heap-quota-swept-comb-grow`, *reviewed* beyond, 6.1); `want`'s formula after
an
evacuation that moved words (*reviewed*: only its cap and the case
"nothing moved" are checked); the order dependence of the refusal step
(above); the holes' trace penalty (a cost, 9.5.1); the proved collector's
tables (malloc'ed, 5 words per page and more for roots and nodes, outside
the quota and the floor, kept between collections; this gap predates the
sweep and the evacuation, which enlarges the table by its target pages:
scope change 9).
**Assumed** (named, unchanged): `entry::derive`'s postcondition (the added
pages are ordinary entries of the tables it checks: E1-E3, whatever their
contents, scope change 6); `sandbox_gc_roots` (with the scope change
below); `sandbox_gc_verdicts` for the heap's compactions and for
`rust_gc_apply_verdicts` itself; 6.1 for its sweeps.

**Scope changes in approved texts (old and new wording)**, made together
with this text and SWEEP.md 6.2 on branch `integrate/collectors`
(2026-12-19; these wordings extend SWEEP.md 6.2's; "old" was the text in
force before):
1. **CONTRACTS.toml, `sandbox_gc_roots.requires`.** Old: "a collection of
   the heap of an untrusted process by toit_gc_collect_inplace
   (TOIT_SANDBOX_RUST_GC), under the heap's lock with the process not
   running". New: "... by toit_gc_collect_inplace (TOIT_SANDBOX_RUST_GC)
   or, in a VM built with TOIT_SANDBOX_RUST_GC_SWEEP, by
   toit_gc_collect_sweep, or, with TOIT_SANDBOX_RUST_GC_EVACUATE, by
   toit_gc_collect_evacuate, under the heap's lock with the process not
   running".
2. **CONTRACTS.toml, `gc_equiv_trans` note**, "each such collection is
   proved to be a spec collection (icollect::collect_ip's ip_done composed
   with bridge::lemma_spec_collection_core_ip_w: gc_steps)". New: "...: a
   compacting one by icollect::collect_ip's ip_done composed with
   bridge::lemma_spec_collection_core_ip_w, a sweeping one
   (TOIT_SANDBOX_RUST_GC_SWEEP) by sweepst::collect_sw's sw_done
   (swbridge::lemma_sw_spec), an evacuating one
   (TOIT_SANDBOX_RUST_GC_EVACUATE) by evst::collect_ev's ev_done
   (evbridge2::lemma_ev_spec), both with the same theorem (gc_steps)"; the
   assumptions it rests on gain "and, for a sweep or an evacuation,
   sandbox_gc_sweep_verdicts (with its extension)".
3. **CONTRACTS.toml, `stack_copy_equiv` note**: "(shrink::
   lemma_same_abstraction; both of its collectors)" gains "; a sweep and an
   evacuation shrink no stack (sweepst::lemma_no_shrink)", and its closing
   list gains sandbox_gc_sweep_verdicts.
4. **CONTRACTS.toml, `prim_retry` note**: "are verified/gc's in-place
   collector, proved ..." becomes "are verified/gc's in-place collector,
   compacting, sweeping (TOIT_SANDBOX_RUST_GC_SWEEP) or evacuating
   (TOIT_SANDBOX_RUST_GC_EVACUATE), proved ... (entry::derive,
   sandbox_gc_roots, sandbox_gc_verdicts, sandbox_gc_sweep_verdicts)".
5. **H-GC-R, the heap accounting's hypothesis on the proved collector's
   collection** (the review's finding B1: an evacuation can end with a page
   more than the heap had; the bound holds, the hypothesis as worded does
   not). The texts in force are not edited on this branch; the evacuating
   build's variant is added beside H-GC-R in `heap_quota_rust.cc` (the
   stub under `#ifdef TOIT_SANDBOX_RUST_GC_EVACUATE`, marked PROPOSED then; in force since 2026-12-19) and
   checked by its own jobs (`heap-quota-rust-evac-step` at LP64, ILP32,
   ILP32-4k; the finding `heap-quota-rust-evac-slack`; the glue's side,
   the group "quota" of `gc-rebuild-evac*`). With approval:
   - **(a) `heap_quota_rust.cc`, the header's H-GC-R** (lines 48-55).
     Old: "TwoSpaceHeap::collect keeps a non-empty subset of the copying
     space's pages (none added: the proved collector has no to-space, its
     entry verified/gc entry::collect_inplace ensures `tn == 0 || 1 <= tn
     <= nf`; the glue SandboxRustCollector::collect keeps pages 0..tn of its
     table and at most page tn as the spare page and frees the others:
     reviewed) and refunds external memory only for registrations it ends
     (...)". New: "TwoSpaceHeap::collect keeps a non-empty set of whole
     pages: a subset of the copying space's pages (the compacting entry
     ensures `tn == 0 || 1 <= tn <= nf`; the sweeping one keeps every page
     of the table with its new top; the glue keeps pages 0..tn and at most
     page tn after a compaction, the pages with a non-zero top and at most
     one of top 0 after a sweep, and frees the others) or, in a VM built
     with TOIT_SANDBOX_RUST_GC_EVACUATE, after an evacuation, a set of
     pages of the table, which includes the pages the glue added before the
     call, each admitted while the heap's pages and external memory plus
     that page stayed within the quota: then the pages kept and the
     external memory before the collection are within the quota
     (sandbox_gc_sweep_verdicts' extension, (E0) and (S5); model-checked,
     gc-rebuild-*, bounded); and refunds external memory only for
     registrations it ends (...)". Formally, the stub's assumption on the
     pages kept, `kept`, against the pages `N` and the live registrations
     `E` before: old `kept <= N`; new `kept <= N || (M > 0 && kept + E <=
     M)` (the second disjunct in the evacuating build only).
   - **(b) docs/sandbox-guarantee.md clause 10** (around line 326). Old:
     "for TOIT_SANDBOX_RUST_GC the collection's contract H-GC-R (no page
     added: proved of the collector, `tn <= nf`, Verus, `verified/gc`
     `entry::collect_inplace`; of the C++ glue around it, model-checked for
     heaps of up to two pages, ESBMC `gc-nodes-*` and `gc-rebuild-*`, and
     reviewed beyond; ...)". New: "... H-GC-R (no page added: proved of the
     compacting collector, `tn <= nf`, Verus, `verified/gc`
     `entry::collect_inplace`, and structural for a sweep, which keeps the
     table's pages; in a VM built with TOIT_SANDBOX_RUST_GC_EVACUATE an
     evacuation may keep a page it added, within the quota: H-GC-R's
     evacuation variant, `heap-quota-rust-evac-step`; of the C++ glue
     around it, model-checked for heaps of up to two pages, ESBMC
     `gc-nodes-*` and `gc-rebuild-*` (for a sweep `gc-rebuild-sweep*`, for
     an evacuation `gc-rebuild-evac*`, the group quota), and reviewed
     beyond; ...)".
   - **(c) docs/sandbox-guarantee.md, "Heap jobs"** (around lines 1456 and
     1477). Old: "(H-GC-R, the TOIT_SANDBOX_RUST_GC configuration's
     collection, `heap_quota_rust`: `TwoSpaceHeap::collect` keeps a
     non-empty subset of the copying space's pages and refunds external
     memory only by ending registrations, ...)" and "The collector itself is
     proved to add no page (`entry::collect_inplace` ensures `tn == 0 || 1
     <= tn <= nf`, Verus, both widths, since branch proofs/heap-bound; it
     has no to-space)". New: "... `TwoSpaceHeap::collect` keeps a non-empty
     subset of the copying space's pages (in a VM built with
     TOIT_SANDBOX_RUST_GC_EVACUATE, after an evacuation: pages of its
     table, which includes the pages it added, with the pages kept and the
     external memory before within the quota; `heap-quota-rust-evac-step`)
     and refunds ..." and "The compacting collector itself is proved to add
     no page (`entry::collect_inplace` ...; it has no to-space); the
     sweeping entry keeps the table's pages (`entry::collect_sweep`: every
     page with its new top); an evacuation adds pages before the call
     (sandbox_gc_sweep_verdicts' extension, (E0), each admitted against the
     quota and, with a floor configured, the floor's room less the start
     bytes; every process since 6ae5f8189)".
   - **(d) `verified/core/TRUSTED.md`, the heap accounting row** (line
     1650). Old: "... and the limit with the collection by H-GC-R, a
     hypothesis whose collector part is proved, `entry::collect_inplace`'s
     postcondition `tn <= nf`, and whose C++ glue part is reviewed". New:
     "... by H-GC-R, a hypothesis whose collector part is proved,
     `entry::collect_inplace`'s postcondition `tn <= nf` (a sweep keeps the
     table's pages; in a VM built with TOIT_SANDBOX_RUST_GC_EVACUATE an
     evacuation may keep a page it added within the quota: H-GC-R's
     evacuation variant, `heap-quota-rust-evac-step`), and whose C++ glue
     part is model-checked, bounded (`gc-rebuild-*`), and reviewed beyond".
   - **(e) `verified/core/src/quota.rs`, the module comment** (line 37).
     Old: "under the collectors' contracts H-GC (the generational one) and
     H-GC-R (the proved one's glue)". New: "... and H-GC-R (the proved
     one's glue; in a VM built with TOIT_SANDBOX_RUST_GC_EVACUATE its
     evacuation variant)". Nothing on the Verus side changes: `acct_ok` is
     about the counters at C++ call boundaries, and the target pages exist
     only inside one call.
   Applied on branch `integrate/collectors` (2026-12-19): clause 10 and
   the core's row now cover a VM built with TOIT_SANDBOX_RUST_GC_EVACUATE.
6. **gc/TRUSTED.md section 10.** (a) Its first paragraph. Old: "the heap of
   an untrusted process has the copying mode's shape and every collection
   of it is one call of the C function `toit_gc_collect_inplace`
   (entry.rs) from `SandboxRustCollector::collect`". New: "... and every
   collection of it is one call of the C function `toit_gc_collect_inplace`
   (entry.rs) or, in a VM built with TOIT_SANDBOX_RUST_GC_SWEEP, of
   `toit_gc_collect_sweep`, or, with TOIT_SANDBOX_RUST_GC_EVACUATE, of
   `toit_gc_collect_evacuate`, from `SandboxRustCollector::collect`, as
   the policy decides (`TwoSpaceHeap::rust_sweep_decide`)". (b) E1: "`smin`
   the C++ shrink room" becomes "`smin` the C++ shrink room (the sweeping
   and evacuating entries pass `usize::MAX` themselves: no stack shrinks)".
   (c) E1 gains, after the sweep's new wording (SWEEP.md 6.2 item 6): "the
   pages the glue adds before an evacuating collection are heap pages of
   the table like any other (E1-E3), whatever their contents: the
   collector reads no word of a page that holds no object (`from_ok`
   constrains object words only)". (d) "What the C++ does with the
   results" gains "after an evacuation: the extension of
   sandbox_gc_sweep_verdicts (EVACUATE.md 9.8)".
7. **TRUSTED.toml**, the item `toit_gc_collect_evacuate`. Its justification
   said "no C++ calls it yet; ... the C++ side and its obligations are
   stage E5", which E5 made false; in force since 2026-12-19 it reads: "(crate feature evacuate, which implies sweep;
   CMake TOIT_SANDBOX_RUST_GC_EVACUATE, hosts only; src/sandbox_gc.cc
   declares it and calls it, in force since 2026-12-19 by independent
   review: gc/EVACUATE.md stage E4, gc/TRUSTED.md section 12, and for what the C++ does before and
   after the call the extension of sandbox_gc_sweep_verdicts, gc/EVACUATE.md
   9.8)", the rest unchanged.
8. **gc/TRUSTED.md, the page source** (section 1, lines 56-60). Old: "no
   `PageSource` implementation is linked into the VM (the VM links the
   in-place collector, which has no to-space: its entry
   `entry::collect_inplace` is proved to keep at most the `nf` pages it
   had, `tn == 0 || 1 <= tn <= nf`, so its reservation of pages is 0)".
   New: the same, then: "In a VM built with TOIT_SANDBOX_RUST_GC_EVACUATE
   the glue reserves pages before the call instead (the target pages of an
   evacuation, `SandboxRustCollector::add_targets`), and charges them to
   the heap's quota as this paragraph asks of a page source: each is
   admitted against the quota (and, with a floor configured, the floor's
   room less the start bytes; every process since 6ae5f8189) and is on the
   heap's page list, counted by `Space::size`, until
   the collection ends (EVACUATE.md 9.8 (E0))".
9. **docs/sandbox-guarantee.md, the floor and the sites that take system
   memory for a sandbox** (around lines 1312-1345). The floor's sites, old:
   "The three sites are `OldSpace::allocate_in_new_chunk` ...,
   `AllocationManager::alloc` and `ObjectHeap::admit_callable_finalizer_node`
   ... The other sites that take system memory for a sandbox are not
   covered". New: the same, plus "In a VM built with
   TOIT_SANDBOX_RUST_GC_EVACUATE (hosts) a fourth: an evacuation's target
   pages (`SandboxRustCollector::add_targets`, admitted by
   `TwoSpaceHeap::rust_evac_room`: the floor's room less the start bytes;
   model-checked by `gc-rebuild-evac*`, group admit, not by a
   `heap-quota-floor-*` job)". The inventory table gains two rows: "target
   pages of an evacuation (hosts, TOIT_SANDBOX_RUST_GC_EVACUATE) | 32 KB +
   the chunk descriptor | at most ceil(nf/4) + 2 per evacuation, `nf` the
   heap's pages, within the quota's and the floor's room | yes (in N while
   held) | yes, with the start bytes as a margin | at the end of the
   collection (freed or pooled; an unused one may stay as the spare page,
   within the quota) | (a), transient" and "the proved collector's tables
   (`TwoSpaceHeap::rust_gc_tables_`, malloc) | 5 words per page, 2 per
   root, 6 per node and 2 per VM node | one set per heap, sized by the
   last collection's table (an evacuation's includes its target pages) |
   no | no | at exit (shrunk by the table policy) | (b) about 0.12 % of the
   heap's pages' bytes on 64-bit hosts (5 words per 32 KB page), plus roots and
   nodes" (the second row is a gap that predates the sweep and the
   evacuation; the evacuation enlarges it by its target pages).
10. **The trust inventories.** gc/TRUSTED.md's table, the row "The VM's
    entry (section 10)": "`toit_gc_collect_inplace` (a plain Rust
    forwarder ...)" becomes "`toit_gc_collect_inplace` and, in the hosts'
    sweeping and evacuating builds, `toit_gc_collect_sweep` and
    `toit_gc_collect_evacuate` (plain Rust forwarders ...)"; its last
    column gains "sandbox_gc_sweep_verdicts for a sweep or an
    evacuation". docs/sandbox-guarantee.md's inventory (around line 2059),
    "gc (4) | ... 1 `plain_rust_item` (the C entry
    `toit_gc_collect_inplace`)" becomes "gc (4; 6 in the hosts' sweeping
    and evacuating builds) | ... 1 `plain_rust_item` (the C entry
    `toit_gc_collect_inplace`; and `toit_gc_collect_sweep`,
    `toit_gc_collect_evacuate` in those builds)".
11. **CONTRACTS.toml, the comment above the gc assumptions** (lines
    152-158). Old: "The C++ side of the proved in-place collector
    (verified/gc, linked with TOIT_SANDBOX_RUST_GC; gc/TRUSTED.md section
    10): what the glue in src/sandbox_gc.cc (SandboxRustCollector) and
    src/heap.cc must do around the call of toit_gc_collect_inplace."
    New: "... around the call of toit_gc_collect_inplace (and, in the
    hosts' sweeping and evacuating builds, of toit_gc_collect_sweep and
    toit_gc_collect_evacuate: sandbox_gc_roots as amended, and
    sandbox_gc_sweep_verdicts, gc/SWEEP.md 6.1 and
    gc/EVACUATE.md 9.8, instead of sandbox_gc_verdicts)."

### 9.9 Device builds

- The device staticlib (`gc-generational/cmpcode.sh` against 19d816fff,
  device profile, features `device-runtime,checked-loop,sandbox-gc`):
  xtensa-esp32 and thumbv7m identical after normalization, .text 120845 /
  107174 bytes (`logs/checks-cmpcode.log`; 8.9's run on its branch:
  `logs/proof-e5-checks-cmpcode.log`). The release-profile setting of
  9.5.0 is not used by the device profile.
- The firmware was **not built** (no ESP-IDF tree in this worktree in
  reasonable time). The argument from the diff instead: every C++ line of
  this stage is under `#ifdef TOIT_SANDBOX_RUST_GC_EVACUATE` or inside the
  existing `#ifdef TOIT_SANDBOX_RUST_GC_SWEEP` regions, neither defined for
  an embedded build (`verified/CMakeLists.txt`, no Kconfig);
  `scripts/strip-host-blocks.pl` removes both as the preprocessor does and
  leaves `src/sandbox_gc.cc` and `two_space_heap.h` identical to the
  branch base f08ba9c60 but for two blank lines (`logs/device-text.log`);
  `src/CMakeLists.txt` adds a block only under
  `TOIT_SANDBOX_RUST_GC_EVACUATE_ENABLED`.

### 9.10 What remains

- E5's detached chain finished (all of `-target` and `-two` passed at both
  widths: 9.8's tags (a)); this round's runs on the new harness (9.11)
  are what remains of the model checker, then the lead's recording of the
  mutants (`mutation-check.sh`).
- The owner: 9.8, SWEEP.md 6.1, H-GC-R's evacuation variant (9.8 scope
  change 5); nothing of either is in force
  (`opentoit-sandbox-artifacts/trusted-texts-for-approval/SWEEP-EVACUATE.md`).
- Time on a quiet machine (thread CPU here at load 26-53).
- The trace's hole penalty in the evacuate mode's sweeps (9.5.1): a page
  lookup without the contiguity assumption, or a glue policy that keeps
  freed evacuated pages for the next allocations; measure first.
- E6 (fused sweep and update) for the longest pause at small heaps
  (9.5.4).
- Seed/name stress for the functions 8.9 changed (`bench_crate.sh`, not
  run).
- The firmware build comparison (9.9: argued from the text, not built).

### 9.11 The second review (B1-B9) and what changed (branch gc/evacuate-e5-review)

Branch `gc/evacuate-e5-review` from `gc/evacuate-e5` (8bf6643ec) with the
main line `wip/collector-proofs` (96fde764a) merged first. The review:
`opentoit-sandbox-artifacts/trusted-review-evacuate/README.md`. Copy,
scripts and logs: `opentoit-sandbox-artifacts/gc-evacuate/e5-review/`.

- **B1 (high): the heap can end an evacuation a page larger.** Confirmed
  (an unused target page kept as the spare page). The sound fix, not a
  carve-out: (a) `heap_quota_rust.cc` gets the evacuating build's variant
  of H-GC-R beside the approved one (PROPOSED then, in force since 2026-12-19; under `#ifdef
  TOIT_SANDBOX_RUST_GC_EVACUATE`): the pages kept `kept`, the pages `N`
  and live registrations `E` before, the quota `M`: `kept % page == 0 &&
  page <= kept && (kept <= N || (M > 0 && kept + E <= M))`, before the
  refunds. Why it is what the glue establishes: `add_targets` takes a page
  only while `rust_evac_room() >= page`, and with a quota that room is at
  most `M - (size + external)` (the floor only lowers it), so after the
  last page `size + E <= M`; no page was added before the first (if none
  is added, `kept <= N`); `apply_sweep` keeps a subset of the table's
  pages, so `kept <= size`; the external memory only falls during the
  collection (the FREE refunds come after the stub's choice). With the
  slack (one page above `M`) the room is 0 and nothing is added. Jobs:
  `heap-quota-rust-evac-step` (REFUND and LIMIT, the step that calls the
  collection) at LP64, ILP32 and ILP32-4k (the hosts' widths; no device
  has the build), 512 properties each, 88 s, 22 s and 23 s; the finding
  `heap-quota-rust-evac-slack` (the variant a page weaker: `kept + E <=
  M + page`) violates "the heap stays within its quota" at all three, so
  the disjunct is what keeps the bound. (b) The glue's side, group
  "quota" of `gc-rebuild-evac*`: for a heap with a quota, the pages kept
  are at most those before or, with the external memory before, within
  the quota; mutant `-external` (the room without the external memory; on two free slots, [1p2]: with one the policy's quota rule already keeps the first target page within the quota).
  A heap without a quota has no such bound (a first version of the
  property omitted the guard; such a heap can keep an unused target page).
  The floor: the harness's admission property at the call (the peak) is
  "the growth mark plus the start bytes free when they were before" (B5);
  after the collection the system has those pages back or the heap keeps
  them, so the peak is the bound. (c) S5 reworded as proposed. (d) H-GC-R's
  new wording, old and new, in 9.8 scope change 5 (a)-(e); the texts in
  force are not edited.
- **B6 + B4 (`want`, the policy paragraph).** `want` is now at most
  ceil(nf/4) + 2 (bounded by the heap as it is) and `rust_evac_last_words_`
  is reset by a compaction ("the first time" is now "while no evacuation
  since the last compaction moved a word", as E0 says); a trusted heap
  takes target pages from the page pool first (not in the pool's reserve
  mode), as its growth does. The policy paragraph's false statements are
  fixed (an unused target page is normally kept as the spare page; a
  trusted heap with a quota is bounded by it; without one by `want` and
  the system's memory). Tests: `evacuate-test` (now also `kinds` with the
  page pool, `TOIT_SANDBOX_GC_TRUSTED_RETAIN_PAGES=16`: target pages with
  old contents, verify mode) and `evacuate-refusal-test` pass; the
  scenarios' numbers are about unchanged (kinds 75 evacuations, 54 moving; weak
  87/77, 86/77 before; deep 198/196; policy 235 sweeps, 233 evacuations; quota 2026,
  2026, 2027; refusal paths 2026, 51, 6, 992 compacting, and
  2026/51/6/994 evacuating: the receive path moved by two steps, within
  the 1 % the test requires).
- **B5 (cross-process).** The fix, a few lines: `rust_evac_room` takes the
  floor's room less the start bytes (`Process::sandbox_start_bytes`,
  default 16 KB on hosts), so an evacuation never takes the system below
  the growth mark plus the start bytes. When that leaves no room for two
  pages the policy does not evacuate (the sweep's waste rule decides);
  with less room than `want`, it evacuates less. Model checker: the
  admission property now names the start bytes; mutant `-margin` (the
  margin 0). Test: `evacuate-test`'s floor scenario (simulated system heap
  4 MB, growth mark 1 MB, every collection adding the target pages it can
  get): with 1 MB of start bytes the heap with its targets held at most
  64 pages (2 MB, the bound exactly); with 0 start bytes 91, beyond it.
  The difference that remains is stated in 9.8's policy, with its bound.
- **B2 (tags).** 9.8's table re-tagged with the configurations [1p0],
  [1p1], [2p1], [1p2] and the commits the verdicts ran on; new properties:
  each target page on the list with a sentinel at its start and nothing
  else written (mutant `-sentinel`), `k <= want` (exceedable only with two
  free slots: the new job `gc-rebuild-evac-slots`, one page and two free
  slots, ILP32, and its mutant `-slots-want`); "a target between the
  heap's pages in address order" is a configuration of `-evac-two` (any
  two of three slots, the target in the third: the address-order property
  covers it), not a property of its own.
- **B3, A3 (scope lists).** 9.8 scope changes 5-11 and SWEEP.md 6.2 items
  7-13. Stale comments fixed: `entry.rs` (the doc of `collect_evacuate`
  and its C entry: the C++ calls it), `gc_rebuild.cc`'s header (the
  accounting group), `counter-access.txt` (the compacting list rebuild;
  `add_targets`), `TRUSTED.toml`'s justification of
  `toit_gc_collect_evacuate`. Searched for "adds no page", "none added",
  "no to-space", "non-empty subset", "pages 0..tn", "every collection ...
  one call", "smin the C++ shrink room", "shrinks stacks": the hits are
  the texts listed, `sandbox_gc.cc`'s prototype comment (the copying
  prototype's in-place collector: true there) and the core's stack
  comments (a compaction may shrink a stack: still true).
- **B7.** S3's composed claim tagged "proved, composed by reading"; the
  stub no longer assumes the tops below `pw` (the `FATAL` on a top `>= pw`
  is reached in the evacuation jobs too: "failure: ..." checks that only
  that and the two other reasons stop the VM); E0's verify-mode check is
  the quota's only.
- **B8.** S6: "outside the verify mode".
- **B9.** E0 says the target pages are on the page list (in `Space::size`
  and the quota) from their addition until (S3); checked at the call (new
  admission property). `copying_current_chunk()` during the collection
  (the list's last page, a target page, while `top_` lies in the old
  allocation page): nothing reads `new_space_used()` then (reviewed, the
  reviewer's argument: within the collection nothing calls it, and
  `Scheduler::process_stats` reads another heap only while its process
  is idle or scheduled, under the scheduler lock).
- **The fast tier (9.6).** No evacuation job fits the 150 s rule: E5's
  smallest configurations took 396-600 s CPU, and every evacuation job
  has at least the one-page configuration's cost; the family stays in the
  slow tier with caps and timeouts from its measured runs
  (`model-check-jobs.sh`, each commented). What the fast tier (the gate)
  does not cover: every evacuation-specific property (admit, quota, nodes
  after an evacuation, waste, moved, policy's evacuation rules); the
  shared `apply_sweep` is in the fast tier through `gc-rebuild-sweep/ILP32`.

**Model-checker runs of this round** (detached, `e5-review/scripts/
mc-chain-review.sh bb84c1a70`, from a snapshot of bb84c1a70, four lanes,
logs `e5-review/logs/mc-review-{A,B,C1,C2,C2f}.log`, marker
`MC-REVIEW-DONE` in `logs/mc-review.log`; the LP64 lanes B and A run after the ILP32 lanes, `mc-chain-review-A.sh bb84c1a70`, marker `MC-REVIEW-LP64-DONE`, because an LP64 job at the head of the shared slow queue held up every smaller job). Verdicts so far: `gc-rebuild-evac/ILP32` 1797 properties passed (586 s CPU, 3.2 GB), `gc-rebuild-evac-target/ILP32` 1797 passed (2110 s, 4.9 GB); `heap-quota-rust-evac-*` (above). Running or queued (the weekly slow tier shares the memory pool): the mutants `-sentinel`, `-margin`, `-external`, `-slots-want` and the seven older ones, `-evac-slots/ILP32`, `-evac-two` at both widths, `-evac` and `-evac-target` at LP64, the sweep's slow jobs (`-sweep-two` both widths, `-two-spare`, `-sweep-three` ILP32 and LP64 at 24 GB, `-sweep/LP64`), and the fast tier of `gc-rebuild`, `heap-quota-rust`, `gc-nodes` on this harness. Until they report, the tags name (a) for those configurations.
