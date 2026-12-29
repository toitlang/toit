# Dense promotion: design, statements, plan (branch `gc/dense-promotion`)

## Status since 2026-12-26 (read first)

The commit of 2026-12-26 (ce4e03ced) removed dense and split promotion and
the minor collection this document builds on (GENERATIONAL.md, status).
Its proofs that still verify are about code that no product path calls;
nothing in this document is in force.

## Historical: describes the collector before 2026-12-26; not in force

Stages D3 and D4: branch `gc/split-promotion`, section 10 (work in progress).

Branch `gc/dense-promotion` from `integrate/collectors` 501c94d57. Proof and
design only: no C++ glue, harness, core, spec, CONTRACTS.toml, TRUSTED text or
in-force text section changed; one new module (`src/gpart.rs`) and its
`lib.rs` line. Tags as in the other documents: **[measured]** (a number from
DEVICE-GEN.md, named), **[proved]** (Verus, this branch), **[read]** (from the
code or the in-force texts), **[estimate]**.

## 0. Short version

- **Where the waste comes from** [read, measured]: the minor collection is
  already a compaction. `gmin::minor_collect` runs `icollect::collect_ip`
  on the young pages: `places` packs the survivors by next fit into a
  PREFIX of the young pages in table order and `slide` moves them there, so
  kept pages `0 .. tn-2` are full up to the next-fit waste and only the last
  kept page is partly filled. T2 then promotes every kept page. The measured
  59-73 % fill of promoted pages is that last page: dl30 promotes 1.77 pages
  per promoting minor collection holding 4.2 KB of survivors (1.03 pages),
  i.e. one full page and a nearly empty one (DEVICE-GEN.md 57).
- **Chosen design: split promotion (S)** (section 2.4): promote the full kept
  pages, keep the LAST kept page young (it becomes the first page of the next
  young space; the allocation window continues in its tail, as aging does
  today). The next minor collection's compaction fills it with the next
  survivors; it is promoted when full. Object-granular, dense placement into
  old pages filled completely, with the compactor that is already proved; no
  extra page, no new table, no new collector code. It is aging (SMALLHEAPS.md
  (d), in force) generalized from "no kept page promoted" to "all kept pages
  but the last promoted".
- **Why not the others** (section 2): (a) the evacuating minor collection
  cannot use the last OLD page's tail as a target without a reduction change
  (the old tail's objects are either non-from objects on a from page, which
  `heap_ok` excludes, or young objects that old objects refer to without a
  card, which breaks `rs_ok` and the shadow reduction: the earlier note's
  "promotion page" overlooked this, 2.1); with fresh in-table targets it has
  the same last-page tail and needs (S)'s young tail page anyway, plus a copy
  and an update pass and target pages: dominated by (S). (b) the Cheney
  scavenge EXISTS in the crate (`cheney.rs`, `copy.rs`, `collect.rs`,
  `statement.rs`: milestones M1-M4, finalizers, weak maps, stack shrinking,
  the bridge to the spec), so a Cheney minor collection costs 8-12
  agent-weeks, not a new proof from nothing; it is the fastest per promoted
  byte, but it needs a worst-case to-space reservation of the young space plus
  a page at every minor collection (3-7 pages on the classic ESP32's policy
  young space), exactly where memory is short: a later option for cycles,
  not the memory fix (2.2). (c) compacting sparse promoted pages later moves
  old objects, which needs a whole-heap update without an old-to-old
  remembered set: that is the evacuating full collection that the measured
  configuration already runs (2.3).
- **Proved on this branch (stage D1)** [proved]: `src/gpart.rs`, 8 new
  verified items, no existing statement changed: the next old space after a
  split promotion is tiled (`lemma_split_old_one`, `lemma_split_after`), and
  the chain minor collection -> mutator -> next minor collection holds
  (`theorem_minor_chain_split`, `theorem_minor_chain_split_next`) with the
  card clause `split_cards_ok` for the old pages (keep the cards of old
  pages holding a gathered slot that now refers to the page kept young; the
  in-force aging clause `gage::age_cards_ok` and "clear none" are instances)
  and every card byte of the promoted pages set (`promo_cards`). Section 6.
- **Expected device effect** (section 5) [estimate from the measured
  counts]: old-space growth per promoted byte 1.37-1.68x -> about 1.03x (the
  next-fit waste); the old-space growth of dl30 / dl60 / service20x2 falls by
  39 / 39 / 25 %, and with it the limit and page-refusal full collections;
  the price is the re-trace of the young tail page's survivors at every
  minor collection (up to one page; on average about half a page where
  promotion is frequent), tunable by a fill threshold.
- **Plan** (section 4): D1 proofs (done here), D2 the glue's precise card
  pass and its proof obligation (optional), D3 glue + T1/T2 texts + model
  checker jobs, D4 device measurement: about 2-3 agent-weeks after this
  branch, against 4-6 (the earlier estimate for (a), which was too low: 2.1)
  or 8-12 (b).

## 1. The mechanism of the waste [read]

- `gmin::minor_collect` = gather (`gscan::gather`) + `collect_ip` on the
  young pages (the from-space table, sorted by address) + scatter. Its pages
  statement `inplace::ip_pages`: `tn` kept pages, a prefix of the table, with
  their new tops `st.tus`; `tiling::kept_dense`: each kept page is dense from
  word 0 to its top.
- `places.rs`: lines of 32 words; the objects that start in one line form a
  block, blocks placed by next fit from the first page's first word. So a
  kept page `p < tn - 1` ends where the next block did not fit: its waste is
  less than one block (typically under 32 words of 1023, about 3 %).
- T2 (in force): "the `tn` kept young pages in table order ... become old
  pages with their new tops as used words"; with aging (`tn = 1`, new top at
  most `TOIT_SANDBOX_GC_AGE_PCT` %) the one kept page stays young.
- Measured (DEVICE-GEN.md 57, classic ESP32, aging 25 on): where minor
  collections promote (dl30, dl60, service20x2: 85-97 % of them), they
  promote 1.77-1.89 pages holding 4.2-5.2 KB of survivors, 59-73 % fill;
  old-space growth per promoted byte 1.68 / 1.68 / 1.37. With aging, only the
  ONE-page case is kept young; the multi-page case promotes the nearly empty
  last page. That is the whole loss, up to the next-fit waste.

## 2. The designs compared

Device costs from DEVICE-GEN.md section 12 [measured]: a minor collection
(policy young space, 2-6 young pages) costs 92-333 kcyc: fixed glue 20-40,
places 9.6-18 per young page (bit walk), update+slide at least 6-7 per young
page, gather 0.7-1.8 per old page, and about 32 kcyc per KB of survivors
(trace + update + slide); the C++ scavenge 29-86 kcyc.

### 2.1 (a) Evacuating minor collection with offset targets

**What.** Trace the young pages, sweep them, copy every survivor into targets
(the last old page's tail first, then fresh pages) with forwarding words,
update roots, gathered slots and copies, free all young pages:
`collect_ev` with targets that may start at an offset.

**Where the targets can be** [read]:
- *The last old page P in the minor collection's from table.* Its prefix
  objects are old. As non-from objects they violate `model::heap_ok`
  (`!in_from(c, h.addr[j])` for every object outside from-space; also
  `others_ok`'s header permissions against `fshape`'s). As from objects
  (young in the minor's view) the old objects that refer to them (old-to-old
  references, recorded by no card since the cards are cleared after every
  promoting minor collection) violate `gen::rs_ok`, so `gen::lemma_minor_objs`
  and `gscan::lemma_old_words` (which need every old-to-young slot gathered)
  do not apply; handing the prefix objects in as roots marks them but does
  not repair `rs_ok`: the shadow nulls the ungathered old-to-prefix slots and
  the write-back statement says nothing about them. Repairing it means a
  third class of from objects (pinned: never moved, references to them need
  no card), i.e. `rs_ok`, `shadow`, `lemma_minor_objs`, `lemma_old_words`,
  T1's E7 relativized: a reduction change, 2-3 agent-weeks on top. The
  earlier note (DEVICE-GEN.md 57, "P's prefix objects as roots") did not
  see this; its 4-6 agent-weeks become 6-9.
- *P outside the table* (a separate target table): `evplace::ev_ok`'s
  `dpg < c.nf`, `update::naddr` through `fs`, `ip_collected`'s pages (`tn =
  nf`) all assume destinations in the table: that is a to-space, i.e. (b)'s
  `St` inside `collect_ev`: SMALLHEAPS.md (a)'s 6-10 agent-weeks.
- *Fresh empty pages in the table* (`ev_ok` as stated, offset 0): the last
  target page is partly filled, the same tail as today; unless it stays
  young, which is (S) with a copy and an update pass more and target pages
  to find before the call.
- *A young tail page T in the table as an offset target* (`ev_ok`'s target
  clause "marked objects of `dpg` below `start(dpg)`, copies above"): T's
  objects are young, so it is re-traced like (S)'s; it also needs the offset
  generalization of `ev_ok`/`sel_ok`/`tdense`/`evcopy` and `evupdate`'s
  target walk (a target page is walked by size from word 0 today; with an
  offset its prefix is walked by start bits), a new minor driver over
  `collect_ev` with its spec theorem, and leaves T's dead objects as fillers
  below its start (holes in promoted pages), where (S)'s compaction removes
  them.

**Device cost** [estimate]: trace + sweep (per young page) + copy + update
(each reference: `find_page` and a top test, EVACUATE.md: the update pass
costs about a trace) per survivor, about 1.5-2x the current per-survivor
cost; fresh target pages reserved before the call (the evacuation's 1.25x
rule); line words for `TG_MARK`. **Proof cost**: 5-9 agent-weeks depending on
the target choice. **Verdict**: dominated by (S) in memory (holes, target
pages), cycles (copy + update) and proof.

### 2.2 (b) Cheney scavenge with forwarding pointers

**What exists** [read]: the crate's first collector is a page-granular
Cheney copy (`cheney.rs`: `St`, `Tos`, the invariant `inv`, next-fit
`place`; `copy.rs`: the copy with its forwarding header; `collect.rs`:
`forward`, the root loop, the scan; `statement.rs`: `collect`, its statement
`collected` = `collected_objs` (`objs_core` + the copies' words) +
`collected_pages`; `fin.rs`, `weak.rs`, `shrink.rs` for it; the bridge
`bridge::lemma_spec_collection_core_w` takes `collected` to the spec). Its
to-space pages come from `space::PageSource`, a trusted contract (TRUSTED.md
section 1) with no implementation linked into the VM.

**A Cheney minor collection** = gather + `statement::collect` on the young
pages (to-space = old-space pages) + scatter. Reused unchanged: the
reduction (`gen::lemma_minor_objs` takes `objs_core` for any `St`; `shadow`,
`gathered`, `lemma_old_words`), the bridge. To change:
- the old tail as the first to-space page: per-page start or capacity
  (`tcopies_ok`'s `st.tloc[0] == (0, 0)`, `tpages_ok`'s permissions of all
  `pw` words and `outside`, `cap_ok`'s page arithmetic, `collected_pages`),
  the old statement the instance with start 0: 1.5-2.5 agent-weeks;
- a verified page source over pages the entry hands in (a new T1 clause for
  their permissions instead of the `PageSource` contract): 1 week;
- the driver and its end-to-end theorem: 1-1.5 weeks;
- the next old space's tiling from `tcopies_ok`'s `succ` chain, the chain
  theorems (nothing young after it: `gmut::theorem_chain_nothing_young`
  applies), `gnext` composition: 1.5-2 weeks;
- aging needs two to-space queues (survivors of nursery pages to a young
  to-space, of aged pages to the old one: the C++ water mark): the scan's
  `processed` order over two queues, 2-3 weeks;
- texts, glue, model-checker jobs: 1-1.5 weeks. Total **8-12 agent-weeks**.

**Device cost** [estimate]: the cheapest per promoted byte: copy + scan of
the survivors only, no mark bits, no places bit walk (9.6-18 kcyc per young
page today), no update pass; close to the C++ scavenge (29-86 kcyc).
**Memory**: the copy cannot stop half way, so the reservation must cover
every young object surviving (`cap_ok`: `rs * (pw - mx) > nf * pw`): the
young pages plus one, 3-7 pages (12-28 KB) on the classic ESP32's policy
young space, at every minor collection, transient; when they cannot be had
the minor collection must become a full one, i.e. most often exactly when
the heap is near its limit. The C++ collector pays this with a permanent
one-page semispace and a one-page young space; with the proved minor
collection's fixed cost (20-40 kcyc glue, the card scan) a one-page young
space costs 1.3-2.7x the C++ (DEVICE-GEN.md 4). **Verdict**: the right
second step for cycles (it removes the per-young-page costs), not the
memory fix; it would replace (S)'s young tail page by appending to the old
tail directly.

### 2.3 (c) Page promotion, then a partial compaction of sparse promoted pages

Promoted pages are old: moving their objects means updating every reference
to them, and old-to-old references are recorded nowhere (the cards record
stores, and they are cleared after promotion). So the "cheap" compaction is a
whole-heap pass: a trace plus an update of every old page, i.e. the
evacuating full collection (`collect_ev`, combined mode `mevac`), which the
measured configuration A already runs on its waste trigger and which still
leaves +40 % peaks. Evacuating sparse pages "at the next minor collection"
would need the old pages that refer to them: the whole old space. Does not
reach dense placement at the cost of a minor collection. **Rejected.**

### 2.4 (S) Split promotion [chosen]

**What.** On `MINOR_DONE` with `tn` kept pages, the glue promotes kept pages
`0 .. m` and keeps `m .. tn` young, `0 <= m < tn`; the policy: `m = tn - 1`
(the last kept page young) when its new top is at most `X` % of the page,
else `m = tn` (today's promotion). The young page is the first page of the
next young space; the allocation window opens at its new top (as with aging
today); the card bytes: those of the old pages as `split_cards_ok` allows
(keep every card byte of an old page that holds a gathered slot whose new
word lies on the page kept young below its new top: one range test per
gathered slot; the in-force aging clause `gage::age_cards_ok`, all kept
pages, and "clear none", the in-force aging glue, are instances), every card byte of the promoted pages
SET (the promoted survivors may refer to the survivors kept young, and no
card scan has seen them).

**Why it is dense.** Promoted pages are kept pages `0 .. tn-2`: full up to
the next-fit waste (< one 32-word line's block). The young tail page is
collected again with the next young space; the compaction puts its survivors
and the new survivors into a prefix again: it fills, and is promoted full.
Dead objects of the tail page are compacted away (no holes).

**Device cost** [estimate]: no new table, no extra page, the same minor
collection; plus (i) the young tail page's survivors are traced, placed and
updated again at each minor collection while it stays young (up to one page;
on promoting workloads about half a page on average: about 2 KB at about 32
kcyc per KB, +60 kcyc on a 150-330 kcyc minor collection; with `X = 50` about
a quarter of that, at the price of promoting tail pages that are 50-100 %
full); (ii) the promoted pages' cards are set, so the next card scan walks
them once (about one page per promoting minor collection, comparable to one
dirty old page today). Pause: the same as a minor collection with up to one
page more of survivors. Risk: aging at 50 % with a four-page young space lost
dl90 (out of memory in 2-3 of 3 runs, DEVICE-GEN.md 4: pages held young
while the old space was at its limit); (S) holds at most one page young, but
D4 must run dl90, and the policy may promote the tail page (`m = tn`) when a
collection runs at the limit (the proof covers both choices).

**Proof cost**: aging's proofs carry over; the new parts are the next old
space with a prefix of the kept pages, the start heap with a split young set,
and the cards of the promoted pages: D1, done on this branch (section 6).

## 3. The chosen design precisely

### 3.1 New spec predicates and theorems (`src/gpart.rs`) [proved]

```rust
/// Survivor j is on one of the first m kept pages (it is promoted).
pub open spec fn promoted(h: H, st: St, m: int, j: int) -> bool {
    0 <= j < h.objs.len() && copied(st, j) && cpg(st, j) < m
}

/// The next old space: the old pages (after the write-back), then kept
/// pages 0 .. m (used words the tops, the promoted survivors at their
/// places with their shrunk sizes, the kept pages' words). m == tn: next_old.
pub open spec fn split_old(c, oc, h, ol, hf, st, m, op, oc2, h2, ol2, op2) -> bool {
    &&& oc2.no == oc.no + m
    &&& forall|p| 0 <= p < oc.no ==> oend(oc2, p) == oend(oc, p)
    &&& forall|p| 0 <= p < m ==> oend(oc2, oc.no + p) == st.tus[p]
    &&& forall|j| ol2.contains_key(j) <==> ol.contains_key(j) || promoted(h, st, m, j)
    &&& forall|j| ol.contains_key(j) ==> ol2[j] == ol[j] && size(h2, j) == size(h, j)
    &&& forall|j| promoted(h, st, m, j) ==> ol2[j] == (oc.no + cpg(st, j), coff(st, j))
            && size(h2, j) == lay(cimg(c, obj(hf, j))).size
    &&& forall|p, o| 0 <= p < oc.no && 0 <= o < oend(oc, p) ==> op2[(p, o)] == op[(p, o)]
    &&& forall|p, o| 0 <= p < m && 0 <= o < st.tus[p] ==> op2[(oc.no + p, o)] == st.tp[(p, o)]
}
pub open spec fn split_old_all(c, oc, h, ol, hf, st, m, op) -> bool;   // every split_old space tiled, bounded, apart
pub open spec fn split_after(c, oc, h, ol, st, tn, op, hf, m) -> bool {
    minor_after(c, oc, h, ol, st, tn, op, hf) && split_old_all(c, oc, h, ol, hf, st, m, op)
}
/// The start heap: survivors as copied (shrunk), others as in h, the new
/// address map; young: the survivors kept young and the dead young objects.
pub open spec fn split_heap(c: Ctx, h: H, hf: H, st: St, m: int) -> H {
    H { objs: after_objs(c, h, hf, st), addr: st.addr2,
        loc: Map::new(h.loc.dom().filter(|j| !(copied(st, j) && cpg(st, j) < m)),
                      |j| if copied(st, j) { (cpg(st, j), coff(st, j)) } else { h.loc[j] }) }
}
/// THE GLUE'S CARD CLAUSE FOR THE PROMOTED PAGES.
pub open spec fn promo_cards(c: Ctx, oc: OCtx, m: int, cp: Map<(int, int), PointsTo<u8>>) -> bool {
    forall|p, o| 0 <= p < m && 0 <= o < c.pw ==> cp[(oc.no + p, o / (CARD_WORDS as int))].value() != 0u8
}
/// T2's relinking for a split (m == tn: gmut::relinked).
pub open spec fn split_relinked(oc, h, ol, st, m, op, oc2, ol2, om) -> bool;

pub proof fn lemma_otiled_prefix(c, oc, h, ol, op, oc2, h2, ol2, op2)      // the first pages of a tiled space are tiled
    requires otiled(c, oc, h, ol, op), obounds(oc, h, ol), oapart(h, ol), oc2.no <= oc.no,
             (same used words, the objects on those pages at the same places and sizes, the same words below the used words),
    ensures otiled(c, oc2, h2, ol2, op2), obounds(oc2, h2, ol2), oapart(h2, ol2);
pub proof fn lemma_split_old_one(c, oc, h, ol, hf, st, rptr, rv, rvp, tused, tn, op, m, oc2, h2, ol2, op2)
    requires mheap_ok(c, h), old_ok(c, oc, h, ol), otiled(c, oc, h, ol, op), obounds(oc, h, ol), oapart(h, ol),
             heap_ok(c, hf), ip_collected(c, hf, st, rptr, rv, rvp, tused, tn), kept_dense(hf, st, tn),
             hf.loc == h.loc, hf.objs.len() == h.objs.len(), 0 <= m <= tn,
             split_old(c, oc, h, ol, hf, st, m, op, oc2, h2, ol2, op2),
    ensures otiled(c, oc2, h2, ol2, op2), obounds(oc2, h2, ol2), oapart(h2, ol2);
pub proof fn lemma_split_after(c, oc, h, ol, rem, st, rptr, rv, g, gk, nodes, nm, ncb, nn, tused, tn, op0, op, m)
    requires (gmut::lemma_minor_after's requires), 0 <= m <= tn,
    ensures exists|hf: H| split_after(c, oc, h, ol, st, tn, op, hf, m);
/// The glue's test with the split rule: a tagged word of a page kept young below its new top.
pub open spec fn young_word(c: Ctx, st: St, m: int, tn: int, w: int) -> bool {
    w % 4 == 1 && exists|p: int| m <= p < tn && kept_on(c, st, p, w)
}
/// THE GLUE'S CARD CLAUSE FOR THE OLD PAGES WITH THE SPLIT RULE (age_cards_ok with young_word for kept_word).
pub open spec fn split_cards_ok(c, st, m, tn, ol, gk, op, cp0, cp1) -> bool {
    forall|q, b| 0 <= q < gk.len() && 0 <= b < c.pw as int / (CARD_WORDS as int)
        && young_word(c, st, m, tn, op[gslot(ol, gk, q)].value() as int)
        && cp0[(gslot(ol, gk, q).0, b)].value() != 0u8
        ==> cp1[(gslot(ol, gk, q).0, b)].value() != 0u8
}
pub proof fn lemma_age_split_cards(c, st, m, tn, ol, gk, op, cp0, cp1)
    requires 0 <= m, age_cards_ok(c, st, tn, ol, gk, op, cp0, cp1), ensures split_cards_ok(c, st, m, tn, ol, gk, op, cp0, cp1);
pub proof fn lemma_kept_age_cards(c, st, tn, ol, gk, op, cp0, cp1)
    requires marks_kept(cp0, cp1), ensures age_cards_ok(c, st, tn, ol, gk, op, cp0, cp1);
pub proof fn lemma_split_tops(...)   requires minor_done(...), ensures 1 <= tn <= c.nf, st.tus.len() == tn, 0 <= st.tus[p] <= c.pw - 1,
                                               every survivor below its page's top;

/// THE CHAIN WITH A SPLIT PROMOTION.
pub proof fn theorem_minor_chain_split(c, oc, h, ol, st, rptr, rv, g, gk, nodes, nm, ncb, nn, tused, tn,
                                       op0, op, cp0, hf, m, oc2, ol2, hs, cps, xs, oms, cp3)
    requires
        mheap_ok(c, h), octx_ok(c, oc), old_ok(c, oc, h, ol), otiled(c, oc, h, ol, op0),
        rs_ok(h, rem_bytes(ol, cp0)), 0 <= ncb <= nn, nodes.len() == nn,
        minor_done(c, oc, h, ol, rem_bytes(ol, cp0), st, rptr, rv, g, gk, nodes, nm, ncb, nn, tused, tn, op),
        forall|key| !gslot_in(ol, gk, key) ==> op[key] == op0[key],
        split_after(c, oc, h, ol, st, tn, op, hf, m), 0 <= m < tn,
        split_cards_ok(c, st, m, tn, ol, gk, op, cp0, cps[0]),  // the old pages' cards (age_cards_ok and "none" are instances)
        promo_cards(c, oc, m, cps[0]),                          // every card of the promoted pages set
        split_relinked(oc, h, ol, st, m, op, oc2, ol2, oms[0]),
        vrun(ol2, hs, cps, xs), vframe(oc2, ol2, hs, oms),
        hs[0] == split_heap(c, h, hf, st, m), old_obj(hs[0], xs[0]) ==> ol2.contains_key(xs[0]),
        marks_kept(cps.last(), cp3), ol2.contains_key(xs.last()) ==> rem_bytes(ol2, cp3)(xs.last()),
    ensures
        forall|j| from(hs[0], j) <==> from(h, j) && !promoted(h, st, m, j),
        old_words_ok(oc, hs[0], ol, op, hs[0].addr),
        (the copies' words: wval(obj(hs[0], j), hs[0].addr, k) at (cpg, coff + k)),
        rs_ok_but(hs.last(), rem_bytes(ol2, cps.last()), xs.last()),          // E7 of the next minor collection
        rs_ok(hs.last(), rem_bytes(ol2, cp3)),                                 // minor_collect's rs_ok
        otiled(c, oc2, hs.last(), ol2, oms.last()), obounds(oc2, hs.last(), ol2), oapart(hs.last(), ol2);   // E6's tiling
pub proof fn theorem_minor_chain_split_next(...)   // the same, carried by gnext::embeds into the next derivation
```

### 3.2 What is reused, generalized, new

- **Reused unchanged**: the minor collection and its statement
  (`gmin::minor_collect`, `minor_done`, `collect_ip`, `places`, `slide`), the
  reduction (`gen`), `gscan`, `tiling::lemma_kept_otiled`, `kept_oc`,
  `kept_ol`, `lemma_otiled_append`, `lemma_old_tiled_scatter`,
  `gage::theorem_aging_remembered`, `kept_on`, `kept_word`, `age_cards_ok`, `gmut`'s step
  model (`vstep`, `vrun`, `vframe`, `vinv`, `lemma_vrun_chain`,
  `after_objs`, `minor_after`, `lemma_cimg_refs`), `gnext::
  theorem_next_derivation`, `embeds`, the bridge (`gbridge`, `gspec`: the
  minor collection is the same, so `theorem_minor_collection` is untouched).
- **Generalized, as new items beside the old ones** (no old statement
  changed): `split_old` (`next_old` = `m == tn`), `split_relinked`
  (`relinked` = `m == tn`), `split_heap` (`aged_heap` = `m == 0`, proved:
  `lemma_split_zero`),
  `lemma_split_old_one` (gmut's private `lemma_next_old_all_one` =
  `m == tn`), `lemma_split_after` (`gmut::lemma_minor_after` plus the split
  spaces), `theorem_minor_chain_split` (`theorem_minor_chain_aging` with
  `age_cards_ok` = `m == 0` up to the card clause; `theorem_minor_chain` =
  `m == tn`, kept separate: there no card needs keeping).
- **New**: `lemma_otiled_prefix`, `promo_cards`, `young_word`, `split_cards_ok` (`age_cards_ok` restricted to the pages kept young), `lemma_age_split_cards`, `lemma_kept_age_cards`.

### 3.3 Aging, cards, nodes, chains, combined modes

- **Aging** is the case `m = 0` (and `tn = 1` today). The in-force rule
  (`tn = 1`, top at most `AGE_PCT` %) stays valid; (S) adds the case
  `tn >= 2`. The policy knob becomes "keep the last kept page young when its
  new top is at most X %" (the proof holds for any `m < tn`).
- **Cards**. Old pages: `split_cards_ok` (keep the cards of old pages holding
  a gathered slot whose new word is a word of the page kept young below its
  new top; any other card byte may be cleared: a slot that refers to a
  promoted survivor needs no mark, the survivor is old now; the in-force
  `age_cards_ok`, all kept pages, is an instance: `lemma_age_split_cards`). The in-force aging glue clears none
  (`lemma_kept_age_cards`); with (S) as the default every minor collection
  would then keep every card, and the card scan would walk every page ever
  written since the last full collection: the glue should implement the
  precise clause (stage D2: the slots are in the slot buffer after the
  write-back, the test is `young_word`: one range, the young page below its
  top). Promoted pages: every card
  byte set (`promo_cards`; at the next scan they are walked once and cleared
  unless the precise clause keeps them). A precise alternative (mark only the
  promoted survivors that refer to the young page) would need a proved pass
  over the promoted pages after the write-back: the same walk, done earlier;
  not worth it.
- **Finalizer and VM nodes**: the collection is unchanged, so the verdicts
  and `gfin::theorem_old_key_delete`, `theorem_queued_keep` are unchanged;
  what changes is the glue's node lists after the collection: nodes whose
  key is a promoted survivor move to the old list (as with promotion), nodes
  whose key is on the young page stay young (as with aging). `rust_gen_is_old`
  answers "on an old page" from the old starts, which then include the
  promoted pages and not the young one. (Corrected after the review of
  2026-12-20, B5: the node classification is recomputed at every collection
  from the old records, `rust_gen_is_old` over the sorted starts taken
  before the call; no state persists, so the `gen-glue-apply` and
  `gen-glue-is-old` harnesses need no split relinking.)
- **Chains**: `theorem_minor_chain_split` ends where `theorem_minor_chain`
  and `theorem_minor_chain_aging` end (E7 but for the running stack, the
  next `rs_ok`, E6's tiling); `theorem_minor_chain_split_next` composes it
  with `theorem_next_derivation`. The full-collection chains
  (`theorem_chain_after_compaction`, `_sweep`, `_evacuation`) start from the
  full collection's result and need nothing: a full collection collects the
  young page with everything else.
- **Combined modes** (sweeping, evacuating full collections): unchanged; the
  young tail page is a young page like aging's.

## 4. Stages

| stage | content | estimate | state |
|---|---|---|---|
| D1 | `gpart.rs`: split next old space, start heap, chain, next derivation | 3-4 days | **done** (section 6) |
| D2 | the precise card clause for the old pages (`split_cards_ok`) as a verified Rust function over the slot buffer (`gscan`'s buffers) so the C++ only applies a byte list; its spec = `split_cards_ok` | 2-3 days | optional (the C++ can test `young_word`, one range per gathered slot, model-checked as `gen-glue-age` checks today) |
| D3 | glue: `rust_gen_age` for `tn >= 2` (promote `0 .. tn-1`: the old records appended, cards SET; keep `tn - 1` young: window at its top), the card clause, the node lists; T1/T2 wording (section 7) for an independent review; model-checker jobs `gen-glue-age` (split group), `gen-glue-relink`, `gen-glue-cards`, `gen-glue-apply`, `gen-glue-is-old` harness updates; verify mode `verify_minor_aged` for the split | 1-1.5 weeks | |
| D4 | classic ESP32 measurement (dl30, dl60, service20x2, alloc20x3, alloc30, steady40, gcload; X = 25/50/100; with and without D2), host ctests in verify mode | 3-4 days | |
| (later) | (b): the Cheney minor collection into the old tail, for cycles | 8-12 weeks | not planned |

Total (S): about 2-3 agent-weeks after this branch.

## 5. Expected device effect [estimate from the measured counts of DEVICE-GEN.md 57]

Old-space growth per promoted byte today: dl30 1.68, dl60 1.68, service20x2
1.37 (promoted 2,694 / 1,703 / 2,983 KB per two runs). With (S) at `X = 100`
the promoted pages are full up to the next-fit waste, about 3 % [estimate:
half a 32-word block per 1,023-word page], so about 1.03:

| workload | growth today KB | with (S) KB | change |
|---|---:|---:|---:|
| dl30 | 2,694 x 1.68 = 4,526 | 2,694 x 1.03 = 2,775 | -1,751 (-39 %) |
| dl60 | 1,703 x 1.68 = 2,861 | 1,703 x 1.03 = 1,754 | -1,107 (-39 %) |
| service20x2 | 2,983 x 1.37 = 4,087 | 2,983 x 1.03 = 3,072 | -1,015 (-25 %) |
| alloc20x3 / alloc30 / steady40 | 118 x 2.51 / 29 x 1.51 / 56 x 1.15 | x 1.03 | small in KB |

(The promoted bytes themselves fall too: tail-page objects that die before
the page fills are not promoted; not counted.)

- **Full collections**: the limit and page-refusal triggers fire per amount
  of old-space growth, so their count falls in proportion: about -39 % on
  dl30/dl60, -25 % on service20x2. For service20x2 (about 270 of 460 Mcyc
  in full collections under the stage-11 policy) that is about -68 Mcyc.
- **Minor collections**: + the tail page's re-trace. At `X = 100`, on
  promoting workloads the tail page holds about half a page: +60 kcyc per
  minor collection [estimate: 32 kcyc/KB x 2 KB], service20x2 668 minor
  collections: +40 Mcyc; at `X = 50` about +10 Mcyc with growth about 1.12
  instead of 1.03. Net on service20x2: about -30 to -55 Mcyc (2.4x -> about
  2.2x the default's GC cycles); dl30/dl60 gain more (their full collections
  are larger).
- **Peaks** (+40 % against the C++ today, DEVICE-GEN.md 4, sum of peaks
  608 against 436 KB): the free tails are 40 % / 41 % / 27 % of the promoted
  pages' bytes; between two full collections the old space carries the tails
  of every promotion since. Removing them lowers the old space at the limit
  by up to that fraction of the growth since the last full collection; we
  expect the peak gap to roughly halve on the promoting workloads [estimate;
  D4 measures it].
- **RAM, tables**: none added. **Pause**: a minor collection with up to one
  page more of survivors (about +130 kcyc at most, 0.5 ms at 240 MHz).

## 6. Proved on this branch [proved]

`src/gpart.rs` (wired in `lib.rs` after `gnext`): `lemma_otiled_prefix`,
`lemma_split_old_one`, `lemma_split_after`, `lemma_age_split_cards`,
`lemma_kept_age_cards`, `lemma_split_start` (private),
`theorem_minor_chain_split`, `lemma_split_tops`,
`theorem_minor_chain_split_next`, `lemma_split_zero` (aging is the
split of no page: `split_heap(.., 0) == gmut::aged_heap`), `lemma_split_all`
(with `m == tn` the promoted survivors are all survivors); specs `promoted`, `split_old`,
`split_old_all`, `shrunk_heap`, `promo_ol`, `split_after`, `split_heap`,
`promo_cards`, `young_word`, `split_cards_ok`, `split_relinked`: 13 verified
items (11 functions and 2 `nonlinear_arith` blocks) in each configuration, no
`assume`, `admit`, `external_body` or trusted item, no existing statement or
proof changed. Verified counts per configuration: see section 8.

## 7. Trusted-text changes: the first draft (history; the text in force is GENERATIONAL.md section 9)

The in-force texts are GENERATIONAL.md section 9 (T1, T2) as amended by
SMALLHEAPS.md 5.2 (aging). Proposed wording (old -> new), applying only when
the split rule is on (a new knob, e.g. `TOIT_SANDBOX_GC_SPLIT_PCT`):

1. **T2, the relinking bullet**, after "otherwise nothing of this happens and
   the text without aging applies":
   - old: "With aging, when `tn = 1` and the kept page's new top is at most
     `TOIT_SANDBOX_GC_AGE_PCT` % of a page ..., the kept page instead stays
     young: ..."
   - new (added after the aging sentence): "With the split rule, when `tn >=
     2` and the last kept page's new top is at most `TOIT_SANDBOX_GC_SPLIT_PCT`
     % of a page, kept pages `0 .. tn - 2` become old pages as without aging
     (appended in table order with their new tops as used words, recorded in
     the old records) and kept page `tn - 1` stays young as with aging (the
     only young page, the allocation window over it from its new top to its
     end, no fresh page); the young pages from `tn` on are freed, each exactly
     once [model-checked: `gen-glue-age`, new group `split_relink`]."
2. **T2, the card bullet**:
   - old: "with aging: none, it writes no card byte ..."; "this drops no
     needed mark: without aging because after the collection no object is
     young ...; with aging because it clears none;"
   - new: "with aging or the split rule: on the old pages it clears a card
     byte only if no gathered slot of that page holds, after the write-back,
     a tagged word of a page kept young below its new top
     (`gpart::split_cards_ok`; testing all kept pages, `gage::age_cards_ok`,
     and clearing none are instances: `gpart::lemma_age_split_cards`,
     `lemma_kept_age_cards`); with the split rule it sets every card byte of every promoted page
     (`gpart::promo_cards`) [model-checked: `gen-glue-age`, groups
     `aging_cards`, `split_cards`]; this drops no needed mark: ... with aging
     and the split rule by `gpart::theorem_minor_chain_split` (the promoted
     survivors are remembered by their pages' cards, the old objects because
     their slots that refer to a survivor kept young were gathered
     (`gage::theorem_aging_remembered`))."
3. **T2, the last paragraph** (the chains), add: "`gpart::
   theorem_minor_chain_split` after a minor collection with the split rule
   (the next old space tiled: `gpart::lemma_split_after`)".
4. **T1, E6 `old_ok`**: "when that collection was a minor collection that
   kept its page young, the old pages ... are those it was handed" -> add
   "; with the split rule, those it was handed, then kept pages `0 .. tn - 2`
   with their new tops"; **E6 `otiled`**: add "after a minor collection with
   the split rule: `gpart::lemma_split_after` (`split_old_all`)"; **E6
   (iii)**: "the previous old pages, then the kept young pages in table order
   (with aging: the previous old pages only; with the split rule: the
   previous old pages, then the kept pages but the last)"; the chain list:
   add `gpart::theorem_minor_chain_split`.
5. **T1, E7**, the aging paragraph ("or, after a minor collection that kept
   its page young, ..."): add "or, after one with the split rule, the young
   objects were the survivors on the page kept young (and objects allocated
   since): an old object that refers to one was old at the card scan and
   remembered then, and its card byte was not cleared (`split_cards_ok`), or it
   is a promoted survivor, whose page's card bytes were all set [proved:
   `gpart::theorem_minor_chain_split`; in this derivation's numbering
   `gpart::theorem_minor_chain_split_next`]; [tested: `verify_minor_aged`
   after a split]".

No change to E1-E5, E8 ("the young pages are the from-space": the young
page kept is a young page), T1's case split, H-ROOTS, H-CARDS.

## 8. Checks

- `verified/gc/check.sh` (all sections: Verus 64 and 32 bits in the three
  configurations, the escape-hatch audit, the tests, no-panic): green.
  Verified items gc / gc-host / gc-dev: 995 / 1002 / 1002 at 64 and at 32
  bits (from 982 / 989 / 989 at `integrate/collectors`: +13 each). Escape
  hatches: unchanged (3 entries, all listed). Tests: 39 + 39.
- `verified/check.sh --only verus,verus32,verus-cargo,verus-gc,rlimit-margin,audit`
  (spec, core, cargo, the collector, the resource margins, the audit):
  passed; it regenerates `verified/THEOREMS.txt` (the new top-level
  theorems; `gage::theorem_aging_remembered` is no longer top-level, `gpart`
  uses it), committed with the proofs.
- The new functions' resource use (64-bit, no features, of the 30,000,000
  limit): `theorem_minor_chain_split` 1.57 M (5.2 %), `lemma_split_old_one`
  0.53 M, `lemma_split_after` 0.50 M, the others below 0.24 M; the
  device configurations' largest share stays `fin::fin_node`'s 39.8 %
  [`verified/check.sh` section rlimit-margin].
- `cmake -DMODE=check -P verified/verification-epoch.cmake`: the epoch is
  unchanged (no input of it changed).
- No `assume`, `admit`, `external_body` or trusted item added; no file
  outside `verified/gc/src/gpart.rs`, `verified/gc/src/lib.rs` (one line),
  this document and the generated `verified/THEOREMS.txt` changed.

## 9. State and next step

- **State**: design chosen (split promotion, section 2.4); stage D1 proved
  (section 6): the next old space and the chain for any split `0 <= m < tn`,
  with the precise card clause for the old pages (`split_cards_ok`, of which
  the in-force `age_cards_ok` and "clear none" are instances) and every card
  byte of the promoted pages set (`promo_cards`).
- **What remains** (section 4): D2 (optional: the card clause as a verified
  function), D3 (glue: `rust_gen_age` for `tn >= 2`, the card clause, the
  node lists; the T1/T2 wording of section 7 to an independent reviewer;
  the model-checker jobs), D4 (classic ESP32 measurement: the growth per
  promoted byte, the full-collection counts, the peaks, the minor
  collections' cost, for `X` = 25 / 50 / 100).
- **Not done here and why**: no fill statement for the promoted pages (that
  each kept page but the last ends less than one block below its sentinel)
  is proved: it is `places`' next fit (`pst`'s third case) but
  `icollect::ip_done` does not expose the placement, so stating it for the
  minor collection means adding a conjunct to `ip_done` (a strengthening of
  `collect_ip`'s statement, which every `choose` of `ip_done` in `gmut`,
  `tiling`, `gnext` and here restates): a separate decision for the owner;
  the measurement (D4) shows the fill directly.
- **Exact next step**: D3, the glue on a branch from this one: in
  `TwoSpaceHeap::rust_gen_age` (`src/sandbox_gc.cc`) accept `tn >= 2` when
  the split knob is on and kept page `tn - 1`'s new top is at most `X` % of
  a page: append kept pages `0 .. tn - 2` to the old records as
  `rust_gen_relink` does, SET their card bytes, keep page `tn - 1` as the
  young page with the window at its top, free pages `tn ..`; clear the old
  pages' card bytes except those of pages whose gathered slots (the slot
  buffer after the write-back) hold a tagged word `w` (`w % 4 == 1`) with
  `w - 1` in `[start(tn-1), start(tn-1) + top(tn-1) * W)` (`young_word`); then extend `gen-glue-age`
  with the groups `split_relink` and `split_cards` and `verify_minor_aged`
  for the split, and send section 7 to review.

## 10. Stages D3 and D4 (branch `gc/split-promotion`)

Branch `gc/split-promotion` from `gc/device-combined` ae4282088 (the measured
device configuration A1h512), merged with `gc/dense-promotion` 459f5dd7b
(eb38e5dd0; one conflict, EVACUATE.md's floor paragraph: the in-force wording
kept, the device branch's stage-11 per-page margin noted). Durable copies,
scripts, logs and the proposed text change: `opentoit-sandbox-artifacts/
gc-dense-promotion/` (`TEXT-CHANGE.md`, `README.md`).

### 10.1 The premise, checked first [measured]

Measurement-only patch `scripts/fill.patch` (never committed): per heap, the
promoting minor collections by kept pages `tn`, and the fill of each promoted
page by position (the single kept page when `tn = 1`, the last kept page and
the others when `tn >= 2`), printed as `GCFILL` at the heap's death;
`scripts/fillsum.sh`. A1h512 (aging 25), classic ESP32 e1, gendrv.

| workload | promoting minors (tn = 1 / 2 / 3+) | fill: single page (tn = 1) | fill: last kept page (tn >= 2) | fill: other kept pages | free tails words: single / last / other |
|---|---|---:|---:|---:|---|
| dl30 | 47 / 156 / 16 | 68 % | 11.5 % (146 of 172 below 10 %) | 95.0 % | 15,237 / 155,919 / 9,967 |
| dl60 | 35 / 138 / 13 | 68 % | 16.2 % | 94.9 % | 11,343 / 129,507 / 9,075 |
| service20x2 | 95 / 156 / 25 | 74 % | 61.5 % | 87.6 % | 25,499 / 71,276 / 26,164 |
| alloc20x3, alloc30, steady40, gc-* | 5-15 each | 49-83 % | 47-87 % | 88-98 % | small |

(e1, one run, `logs/e1-fill-x-me-y0a25+ms.fs.pd.m512@ysTkuF1h-gendrv-r1.txt`;
the second run was not taken before the reboot. Host 64-bit, 32 KB pages,
`logs/host-premise.sum`: the same shape, other pages 93-99 % full, last
pages 4-23 %.)

- **Confirmed for the promoting workloads**: the pages `0 .. tn-2` are 88-95 %
  full (dl30/dl60 95 %: the next-fit waste of Toit's 500-element arraylets,
  at most 496 words; service20x2 88 %), and the last kept page is the sparse
  one (dl30 11.5 %, dl60 16 %: 86 % of the free tails).
- **Not the whole waste**: the single kept page of `tn = 1` collections
  (promoted because it is over the aging percentage, 68-74 % full) is 8-21 %
  of the free tails; in service20x2 the last kept page is 62 % full and the
  inner pages' next-fit waste (12 %) is a fifth of the tails. So the split is
  applied to every `tn >= 1` that aging leaves (a single page above
  `AGE_PCT` stays young too, `m = 0`): the remaining waste is the inner
  pages' next-fit waste.

### 10.2 The glue (D3) [code, model-checked, tested]

`src/sandbox_gc.cc` (hosts and the experimental device build), knob
`TOIT_SANDBOX_GC_SPLIT=X` (0 = off, the default; capped at 50 since
67321b990, review B1: at X = 100 single pages kept young cost 2.1x the GC
cycles, section 10.4; the experimental device build's Kconfig default is
25 since 2e74761b0):
`rust_gen_split_wanted` (the last kept page's new top below X % of a page,
any `tn >= 1`); aging is decided first and is unchanged. When the split
applies: the slot buffer, zeroed before the call, is read right after the
call (`rust_gen_split_keep`: each entry up to the first zero whose slot word
is a tagged address on the page kept young below its new top marks its old
page, found by binary search over the sorted old starts); `rust_gen_split`
clears the old pages' card bytes except on the marked pages, appends kept
pages `0 .. tn-2` to the old records with every card byte set, rebuilds the
page list (old pages, promoted pages, the young page), frees the young pages
from `tn` on and opens the window at the young page's top (no fresh page).
Verify mode: `verify_minor_split` (page list, promoted records, promoted
pages' cards, and the remembered set of the young page over every old
object, the running stack included). GCGEN2: `split=`, `split_young=`,
`promoted_pages=`.

Which theorem each case instantiates: aging (`tn = 1`, top at most
`AGE_PCT` %, no card written) `gmut::theorem_minor_chain_aging` (in force),
also `gpart::theorem_minor_chain_split` with `m = 0`; the split with `tn >=
2`: `gpart::theorem_minor_chain_split` with `m = tn - 1` (`split_cards_ok`
with `young_word` over the one page `tn - 1`, `promo_cards`,
`split_relinked`, `lemma_split_after`); the split with `tn = 1`: the same
theorem with `m = 0` (`promo_cards` vacuous, `lemma_split_zero`); otherwise
`gmut::theorem_minor_chain`. Full collections (compaction, sweep,
evacuation) collect the young page with everything else: unchanged. The
tail-nursery prototype (`TOIT_SANDBOX_GC_TAIL`) does not call
`collect_minor`: unaffected.

Model-checker jobs (`verified/cxx/harness/gen_split.cc`,
`annotated/mc-mutants/gen-split.sh`; LP64, ILP32 and ILP32-4k, fast tier):
`gen-glue-split` (groups `split_when`, `split_relink`, `split_old`,
`split_window`, `promo_cards`, `split_cards_ok`, `split_clear`,
`split_frame`; the card writers stubbed by their contracts),
`gen-glue-split-keep` (`keep_ok`, `keep_exact`: the keep bytes are set
exactly for the pages of the qualifying gathered slots, real memory),
`gen-glue-split-set-cards` (`set_cards`). Corrected after the review of
2026-12-20 (A11; DENSE.md said "one mutant per property group", which was
false: `split_clear` and `split_frame` had none, nor the device class):
at d57792ef4 `gen-glue-split-keep` also has `keep_reads` (the keep test
stores only into its keep bytes; A6) and `set_cards` requires
`NEW_SPACE_POINTERS` (B2); 14 mutants per width, every property group
with one (`-free-young`, `-records`, `-window`, `-promo-cards`,
`-cards-ok`, `-when`, `-index`, `-frame`, `-clear`, `-keep-first`,
`-keep-store`, `-keep-range`, `-set-cards-overrun`, `-set-cards-value`),
and at ILP32-4k one per family (`-index`, `-keep-range`,
`-set-cards-overrun`); all killed; verdicts LP64 / ILP32 / ILP32-4k:
`gen-glue-split` 0/538, 0/546, 0/546; `-keep` 0/278 each; `-set-cards`
0/245 each (`logs/mc-gen-glue-split-d57792ef4.log`).
`mutation-check.sh` lists no gap of these families.

Host tests: `minor-test.toit` mode `split` (survivors over three pages per
round, old holders referring to the young page across later collections);
ctests `minor-test.toit-{split,paths,stress}-split-age{0,50}` (X = 50;
X = 100 before the cap), `-{split,stress}-split30-age0` (X = 30: the knob
on and the split off above 30 %; review B4) and
`-{split,stress}-rust-minor-{sweep,evacuate}-all-split-age{0,25}` in verify
mode; the whole sandbox ctest set with the split on (X = 100, aging 25,
verify mode) in rust-minor-evacuate-all and rust-minor-sweep-all: 230/230
each; at 2e74761b0 (the cap at 50) with X = 25: 232/232 each, minor-test
32/32 (`logs/ctests-split.out`). A defect check: the keep test disabled (every old page's cards
cleared) stops the VM in verify mode on the split test ("a card cleared that
the remembered set needs").

The trusted texts were not edited on the branch (in force since the merge
into `integrate/round-4a`, GENERATIONAL.md section 9); the proposed wording (corrected against
section 7: the knob name, the strict test, `tn >= 1`, the page clause, the
slot buffer as a reviewed point, the order in `collect_minor`, the verify
function) and the points a reviewer should attack are in
`gc-dense-promotion/TEXT-CHANGE.md`.

### 10.3 Checks [checked]

- `verified/gc/check.sh`: all configurations green (gc / gc-host / gc-dev /
  gc-a512 995 / 1002 / 1002 / 1002 at 64 and 32 bits; `gpart.rs` verifies in
  the `gc-a512` configurations), audit, tests, no-panic.
- `verified/check.sh --only verus,verus32,verus-cargo,verus-gc,rlimit-margin,audit`:
  passed; `THEOREMS.txt` unchanged. `render.sh --check` ok; verification
  epoch unchanged (1a26eb71, recorded); `mc-pitfall-check.sh` ok;
  `counter-access-check.sh` ok (rust_gen_split listed); `device-mc-check.sh`
  failed on the three new families (no 4 KB run), fixed by `device_pages`
  entries. (Corrected, review B5: their ILP32-4k jobs did run after the
  reboot, at ed7dde45f: 0/546, 0/271, 0/245, `logs/mc-gen-glue-split-2.log`;
  `device-mc-check.sh` then ok.)
- At d57792ef4 (the review's mutants and properties; logs named by the
  commit): fast tier with mutants of `gen-glue` (the split families
  included), `gc-rebuild`, `heap-quota-rust-gen`: failures 0, no verdict 0
  each; `mc-pitfall-check.sh`, `device-mc-check.sh`, `counter-access-check.sh`
  (84 accesses), `render.sh --check` ok, epoch 1a26eb71 recorded;
  `mutation-check.sh` (not `--record`): no coverage gap (267 of 270
  families with mutants, 331 of 368 groups guarded, the rest listed); its
  85 problems are all "no recorded killed run of its current text" of
  mutants this checkout did not run (`gc-rebuild-evac` slow tier,
  `heap-quota-rust`, `scheduler-worker-handoff`, `gc-sweep-tails`, ...),
  none of the split families' (`logs/mutation-check-d57792ef4-b.log`).
- Default builds byte-identical: the device staticlib (`cmpcode.sh`, Xtensa
  and thumbv7m) against `gc/device-combined`; the default firmware f2 of
  `gc/device-combined`, of the merge and of the head: 17 of 17 loaded
  sections identical (`logs/cmp-loaded.log`). At 2e74761b0 (the Kconfig
  default X = 25): f2 against 648409feb's 16 of 17 identical, only
  `.flash.appdesc` (the version string; `logs/cmp-loaded-final.log`); the
  staticlib identical (`logs/cmpcode-final.log`).

### 10.4 D4: measured [measured]

Classic ESP32 e1, gendrv, 4 runs per configuration (DEVICE-GEN.md
sections 75-78, `logs/tables-split.md`); medians, against the default
firmware (C++ collector):

| | default | A1h512 (X = 0) | **X = 25** | X = 50 | X = 100 |
|---|---|---|---|---|---|
| GC Mcyc six (x default) | 1,560 | 1,571 (1.01) | **1,638 (1.05)** | 1,870 (1.20) | 3,306 (2.12) |
| wall s six | 46.44 | 48.11 | **48.58** | 50.33 | 60.16 |
| sum of the workloads' peaks KB | 428 | 624 | **584** | 552 | 536 |
| least free at a collection KB | 4.1 | 1.2 | 2.1 | 2.2 | 2.8 |
| dl90 completed (of 4) | 0 | 4 | 4 | 0 | 4 |
| old-space growth per promoted byte, dl30 / dl60 | | 1.74 / 1.67 | 1.17 / 1.16 | 1.09 / 1.10 | 1.06 / 1.04 |

- **The memory gap closed partly**: 40 KB of 196 at X = 25 (72 at X = 50,
  88 at X = 100). The split removes the promoted pages' sparse last page
  (dl30's peak 108 -> 92 KB, the default's 96); the rest of the gap is the
  young space of the multi-process and small workloads and the old pages'
  tails between full collections, which promotion does not touch.
- **The cost** is more minor collections, not dearer ones: per collection
  -0.4 % to +4 % (the zeroing of `room` words +0-2 kcyc; the card scan with
  the promoted pages' set cards inside the call's 0-3 %), but dl30 +28 %,
  alloc30 +22 %, alloc20x3 +19 % more minor collections (the page kept
  young holds young space; its survivors are traced and copied again).
- **X = 25 chosen**, the experimental build's Kconfig default since
  2e74761b0. X = 50 lost dl90 in every run; X = 100 doubles the GC cycles
  (single pages kept young at any fill), hence the cap at 50.
- Soak and C6: DEVICE-GEN.md section 78.

### 10.5 What remains

- *The inner pages' next-fit waste* (5 % dl30/dl60, 12 % service20x2):
  only a placement that back-fills earlier pages (a change of the proved
  `places`/`slide` and their theorems) removes it.
- *The slot buffer's count and contents* (review item 2): **done** on
  branch `gc/slotbuf-post` (artifacts `gc-slotbuf-post/`), proof only.
  `gmin::minor_collect`'s ensures gained one conjunct (no other changed):
  `r.0 == MINOR_DONE ==> gscan::sbuf_post(*c, *oc, ol, r.4@, *old(sp),
  *final(sp), sptr, rcap - rlen)`, where `sbuf_post` says: the `ng =
  r.4@.len()` entries fit (`ng <= rcap - rlen`), the words `0 .. ng` are
  the gathered slots' addresses (`sbuf_ok`), none of them 0 (a reference
  slot is never an object's header word: `lay.lo >= 1`), and the words
  `ng .. rcap - rlen` are those before the call (`sbuf_rest`, whole
  permissions, so their values). The frame `sbuf_rest` is new in the
  ensures of `scan_obj`, `scan_step`, `scan_page` and `gather` (each
  unconditional: a refused append writes nothing), with
  `gscan::lemma_rest_trans`; `gmin::lemma_sbuf` gained the non-zero
  conjunct. `entry::collect_minor`'s ensures cannot name the ghost state
  its derivation creates: it asserts `sbuf_post` for the derived buffer in
  its body (Verus checks it, as it does `ip_pages`). The link to the card
  clause, the theorem the texts cite: `gpart::lemma_split_keep_cards`:
  from `sbuf_post` and the glue's zeros before the call (`sp0`'s words
  initialized to 0, reviewed: the `memset` when X > 0), the words the
  keep test reads (`gpart::keep_entry`: below `room`, no zero word up to
  it) are exactly the first `ng`, and the page-wide keep test
  (`gpart::keep_cards_ok`: a non-zero card byte of old page `p` stays
  non-zero when a word the test reads is the address of a word of `p`
  holding a `young_word` after the write-back) implies
  `gpart::split_cards_ok` (what `theorem_minor_chain_split` takes).
  Composition with the model checker: `gen-glue-split-keep`'s `keep_ok`
  (the keep byte of an entry's page set) and `gen-glue-split`'s
  `split_cards_ok` group (no card byte of a page with its keep byte set
  written) together give `keep_cards_ok`, with the page found by the
  sorted index as both jobs check. Checks: `verified/gc/check.sh` green, gc / gc-host /
  gc-dev / gc-a512 995 / 1002 / 1002 / 1002 -> 998 / 1005 / 1005 / 1005 at
  64 and 32 bits (the new `lemma_rest_trans`, `lemma_split_keep_cards`);
  rlimits of the changed functions within +5 % (`scan_obj`), +16 %
  (`scan_page`), +12 % (`scan_step`), +2 % (`minor_collect`); verification
  epoch unchanged (1a26eb71; `verified/gc/` is no input); the device
  staticlib identical (`cmpcode.sh`, Xtensa and thumbv7m);
  `verified/check.sh --only verus,verus32,verus-cargo,verus-gc,rlimit-margin,audit,contracts,epoch`
  passed, `THEOREMS.txt` regenerated (top-level theorems of the gc crate
  51 -> 52: `lemma_split_keep_cards`), `CONTRACTS.toml` unchanged (no
  exec entry's contract changed). The proposed
  wording replacing the A5/A9 UNPROVED line by "proved":
  `gc-slotbuf-post/TEXT-CHANGE.md`.
- *A precise card pass* for the promoted pages (stage D2): not visible in
  the measured cost (above).

