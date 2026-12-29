# A proved generational collector: specification and proof architecture

## Status since 2026-12-26 (read first)

The commit of 2026-12-26 (ce4e03ced) replaced the minor collection this
document describes. The VM's minor collection is now the object-granular
`scav_run::scavenge_minor` behind `entry::derive_scavenge`
(verified/gc/TRUSTED.md section 11), proved memory-safe only; what is
proved, assumed and UNPROVED for it is docs/sandbox-guarantee.md section
2.8. For this document, per section:

- Sections 1, 2, 8 and 10 to 12 (the abstract statement, the stage A
  to B2 proofs, the tiling and the chain): the proofs still verify
  (`verified/gc/check.sh`), but no product path calls the code they are
  about: `gmin::minor_collect`, `gentry::check_octx` and
  `grun::mark_running` are entry points that no verified code calls
  (verified/THEOREMS.txt part 2), and `gspec::theorem_minor_collection`,
  `gbridge::lemma_spec_minor` and the `gnext`, `gage`, `gpart`, `gmut`
  chain theorems are about that code. They are kept for the proof work
  that will reuse them (docs/sandbox-guarantee.md section 2.8, U2).
- Section 3 (the write-barrier obligation): the analysis before stage D;
  its 3.3 is the change that section 14 made (verified/core/TRUSTED.md
  cites both).
- Section 14 (stage D: the core's barrier contract, `view.rs`'s
  `rs_held`, `Heap::set_word`): still true of the core; its trusted part
  is verified/core/TRUSTED.md, which is in force. No collector derivation
  point consumes it since 2026-12-26.
- Section 13 (stress fixes): still true; it is about the proof stability
  of modules the compacting collection uses (`slide`, `places`, `fin`,
  `itrace`, `weak`); the functions it names did not change (fin.rs only
  gained the unused `fate_gen` theorems).
- Sections 4 to 7, 9 and 15 to 17 (design, plans, the trusted texts T1
  and T2, the VM integration, the policy, the glue's model-checker jobs
  and the reviews): about code, knobs and jobs that were removed.
  **Section 9's T1 (`entry::derive_minor`) and T2 are not in force for
  any code.** The name `sandbox_gc_minor_verdicts` now denotes a
  different text, for the new glue (verified/CONTRACTS.toml).

## Historical: describes the collector before 2026-12-26; not in force

Growing the proved collector (`verified/gc`) into a generational one with
the features of the C++ collector it replaces. Stage A: branch
`gc/generational-stage-a` (from `wip/collector-proofs` c58df6cbf, merged as
0aa6bb78f). Stages B and B': branch `gc/generational-stage-b`. Durable
copy: `opentoit-sandbox-artifacts/gc-generational/README.md`.

## Status per stage

| Stage | Status | Where |
|---|---|---|
| A: statement, invariant, soundness, card scan, write-back | **done** (50 items) | `gen.rs`, `gscan.rs`; sections 1-7 |
| B: the minor driver end to end, weak processing vs. shadow, full-buffer fallback, differential test | **done** (14 items, 2 tests) | `gmin.rs`, `tests/collect.rs`; section 8 |
| B': the bridge to the spec (`collection`, `gc_steps`) | **done for the state after weak processing** (3 items); the transfer of weak processing from the shadow chain to the real heap: done in B'' | `gbridge.rs`; section 8 |
| B2: T1/T2 proposed texts | **done** | section 9 |
| B2: B'' (post-weak-processing state, end-to-end theorem `gspec::theorem_minor_collection`) | **done** (13 items) | `gspec.rs`; section 10 |
| B2: density clause and `otiled` (tiling of kept pages from `collect_ip`, shrinks E6) | **done** (25 items): `ip_done` now carries `kept_dense`, `lemma_kept_otiled` gives `otiled` for the kept pages, `lemma_old_tiled_scatter` and `lemma_otiled_append` for the next old space | `tiling.rs`; section 11 (branch `gc/generational-density`) |
| B2: the chain closed (`tiling::theorem_next_old_tiled`), robustness of `slide`, `collect`, `lemma_objs` | **done** | `tiling.rs`, `gmin.rs`, `slide.rs`, `statement.rs`; section 12 (branch `gc/generational-chain`) |
| D: the core's barrier contract (section 3.3): `rs_inv` in `Heap`'s type invariant, the card-byte link, `set_word`'s contract, the running stack's card | **done** on branch `gc/generational-core-barrier-2`; device code identical to before; one trusted-text extension (`Heap::set_word`; the `Heap::new` sentence withdrawn), **in force since 2026-12-19** (`verified/core/TRUSTED.md`) | `verified/core/src/view.rs`, `grun.rs`; section 14 |
| F (part): policy with data, glue model-checker jobs | **done on `gc/generational-stage-c2`**: freed-share rule off by default (it was not the cause of the full collections), full-collection cost analysed, 7 glue jobs written | section 16 |
| C: VM integration, host first | **wired and measured** on the side branch `gc/generational-stage-c` (T1/T2 in force since 2026-12-19 by independent review, section 9): `entry::derive_minor` (T1, **in force since 2026-12-19**), the verified `entry::collect_minor`, the C++ glue behind CMake `TOIT_SANDBOX_RUST_GC_GEN` (hosts only), verify mode, tests, measurements; one contract mismatch found and fixed (finalizer nodes of old keys, `gfin.rs`) | `entry.rs`, `gentry.rs`, `gfin.rs`, `src/sandbox_gc.cc`; section 15 |
| E: the C++ primitives' card clause (for the generational collector; relied on since 2026-12-19 by T1's E7, hosts' TOIT_SANDBOX_RUST_GC_GEN builds) | **done for all 150 primitives of the untrusted set** (branches `gc/generational-stage-e`, `gc/generational-stage-e2`): VeriFast `refs_kept` (writes no reference) for 89 bodies, `carded` + `marks_kept` over the card table (`model/card_table.h`) for the 8 copy-on-write writers, ESBMC `card:` group for task_transfer and, since stage E2, the 10 other model-checker-only bodies (process_send, task_new, encode_error, timers, events: none writes a reference), 42 unreachable (Rust ports); open: the hypothesis `covered` (review note: README "The card clause"); no defect found | `verified/CONTRACTS.toml` `[prim_cards]`; `verified/cxx/annotated/README.md` "The card clause" |
| Consolidation and the trusted-text review | the side stack merged onto the main line; findings 1-6 and 8-10 fixed: a skipped full collection keeps the full collection owed (code, test, job `gen-glue-skipped`), T1 with two cases (untrusted heaps: H-CARDS-U; trusted heaps: also H-CARDS-T and H-ROOTS-T), T1 and T2 rewritten with every clause tagged, `set_word`'s requires tightened, the `Heap::new` sentence withdrawn; T1 and T2 still **PROPOSED** | section 17 (branch `gc/generational-consolidated`) |
| F (rest) | open | section 6 |

Inputs: the design study `opentoit-sandbox-artifacts/full-gc-study/README.md`
(feature matrix, obligations (a)-(i), the barrier prototype
`src/proto_gen.rs`), the measured verdict of
`opentoit-sandbox-artifacts/gc-tail-nursery/README.md` (only a card-marking
variant pays, and only on large heaps), `TRUSTED.md`, and the C++
generational collector (`src/third_party/dartino/two_space_heap.cc`,
`gc_metadata.h`).

Confidence marks as in the study: **[proved]** checked by Verus in this
branch at both word sizes; **[read]** read in the code; **[measured]** an
earlier artifact's measurement; **[estimate]** mine.

## 0. Short version

- **The architecture is a reduction, not a second collector.** A minor
  collection = (1) a proved card scan (`gscan::gather`) that copies the
  young references found in the reference slots of remembered old objects
  into the root array, after the real roots; (2) the existing, unchanged
  `icollect::collect_ip` run on the young pages only, with that extended
  root array; (3) a proved write-back (`gscan::scatter`) of the updated
  extra roots into their slots. `collect_ip` cannot tell the difference
  between this and a whole-heap collection of a heap whose old objects
  hold no young references (the *shadow* heap, `gen::shadow`), which is
  `heap_ok` (`gen::lemma_shadow_ok`) **[proved]**. So the 521 existing
  proofs are reused untouched, no existing statement or trusted text
  changes, and no heap invariant gains a generation attribute.
- **The statement** (`gen::minor_objs`) is the whole-heap object statement
  restricted correctly, over the *real* minor heap: every young object
  reachable from the roots through any objects is kept (promoted); only
  young objects move, and only those a young trace from the roots and the
  remembered objects reaches; old objects keep their addresses and are all
  kept; kept objects have distinct tagged addresses; no kept object
  (old ones included) has a dangling reference; the roots hold their new
  values. `gen::lemma_minor_objs` derives it from the whole-heap statement
  on the shadow **[proved]**; `gscan::lemma_old_words` shows the old
  objects' words are their abstract words under the new address map after
  the write-back **[proved]**.
- **The remembered-set invariant** (`gen::rs_ok`, card granularity
  `gen::rs_cards`): every old object holding a young reference is
  remembered (its header's card is dirty). **Soundness** of the minor root
  set: `gen::lemma_rs_sound` (every young object reachable from the roots is
  on a young path from the roots or a remembered slot) and
  `gen::lemma_minor_roots` (hence reachable in the shadow from the extended
  root array) **[proved]**; `gen::lemma_rs_needed` shows the invariant is
  necessary **[proved]**.
- **The barrier**: the core's existing store contracts already preserve the
  invariant (the study's `proto_gen::store_field_rs` etc. **[proved]**);
  what must be added to `verified/core` is plumbing, not new reasoning:
  section 3 lists the exact contract delta (a ghost young boundary and
  `rs_inv` in `Heap`'s type invariant, barrier-before-store order,
  `set_word`'s trusted contract, an open link from `card_marked` to the
  card byte, the running stack).
- **Design** (section 4): generations off on the classic ESP32 (the minor
  degenerates to the current collector) [superseded by later stages: the
  experimental device builds run the minor collection on the classic
  ESP32, DEVICE-GEN.md and Kconfig TOIT_SANDBOX_RUST_GC_EXPERIMENT; the
  default device build has no proved minor collection]; on hosts/SPIRAM a young space of
  whole pages (1-4 MB on hosts), en masse promotion, the existing cards
  (32 words, header card, `GcMetadata` remembered set), clean old pages
  skipped by their card bytes, cards cleared freely after any collection
  (no proof obligation), finalizers and weak maps exactly as `collect_ip`
  treats objects outside from-space.
- **Proved so far**: stage A 50 new verified items (571 at 64 and at 32
  bits, was 521), stages B/B' 18 more (589), stage B'' 13 more (602):
  `gspec::theorem_minor_collection`, a minor collection from the core's
  state is a spec `collection` and a `gc_steps` step (section 10.1). Every
  new function under 50 % of its resource limit (all verify with
  `--rlimit 5`), no `assume`, `external_body` or trusted item added.
- **Plan** (section 6): stages B-F, about 8-13 agent-weeks after A.

## 1. The abstract statement

Vocabulary reused from the crate: the heap `model::H` (objects as words,
addresses, from-space locations), `model::from` (= young), `heap_ok`,
`statement::{refers, path, reachable, live, val_live, objs_core,
collected_objs}`, `cheney::{St, copied, is_ref}`.

### 1.1 Young, old, the minor heap (`src/gen.rs`)

```rust
pub open spec fn yref(h: H, v: AVal) -> bool            // v refers to a young (from-space) object
pub open spec fn old_obj(h: H, j: int) -> bool          // 0 <= j < n && !from(h, j)
pub open spec fn mheap_ok(c: Ctx, h: H) -> bool         // heap_ok without prog_ref_ok
pub proof fn lemma_heap_ok_mheap(c: Ctx, h: H) requires heap_ok(c, h), ensures mheap_ok(c, h)
```

Old objects (old pages of the process heap, and the program heap) are
outside from-space; unlike in `heap_ok` they may refer to young objects.

### 1.2 The remembered-set invariant

```rust
pub open spec fn rs_ok(h: H, rem: spec_fn(int) -> bool) -> bool {
    forall|j: int, k: int| old_obj(h, j) && is_ref(obj(h, j), k) && #[trigger] yref(h, obj(h, j).words[k])
        ==> rem(j)
}
pub const CARD_SHIFT: usize = 8 /* 64-bit */ | 7 /* 32-bit */;   // = core layout::CARD_SIZE_LOG_2
pub open spec fn card_of(a: usize) -> int { (((a - 1) as usize) >> CARD_SHIFT) as int }  // = core view::card_index
pub open spec fn rem_of(h: H, dirty: spec_fn(int) -> bool) -> spec_fn(int) -> bool {
    |j: int| old_obj(h, j) && dirty(card_of(h.addr[j]))
}
pub open spec fn rs_cards(h: H, dirty: spec_fn(int) -> bool) -> bool { rs_ok(h, rem_of(h, dirty)) }

pub proof fn lemma_rs_mono(h, rem, rem2)          // a larger remembered set is one
pub proof fn lemma_rs_empty_young(h: H, dirty)    // no young object: holds for every card table
    requires forall|j: int| !#[trigger] from(h, j), ensures rs_cards(h, dirty),
```

`lemma_rs_empty_young` is why the cards may be cleared after every
collection without any proof obligation: with en masse promotion the
young space is empty after a minor and after a full collection.

The executable scan reads the remembered set from the card bytes:
`gscan::rem_bytes(ol, cp) = |j| ol.contains_key(j) && cp[(opg(ol, j),
ooff(ol, j) / 32)].value() != 0` (old page `p`'s card `q` covers its words
`32 q .. 32 q + 31`). The entry obligation of a minor is
`rs_ok(h, rem_bytes(ol, cp))` (section 5, T1).

### 1.3 Soundness of the minor root set

```rust
pub open spec fn mroot(h, rv, rem, b) -> bool      // a root value refers to b, or a reference slot of a remembered old object does
pub open spec fn ypath(h, rv, rem, p: Seq<int>, j) -> bool  // starts at an mroot referent, all objects young, each refers to the next
pub open spec fn yreach(h, rv, rem, j) -> bool { exists|p| ypath(h, rv, rem, p, j) }

pub proof fn lemma_rs_sound(h: H, rv: Seq<AVal>, rem: spec_fn(int) -> bool, j: int)
    requires rs_ok(h, rem), from(h, j), reachable(h, rv, j),
    ensures yreach(h, rv, rem, j),

pub proof fn lemma_rs_needed(h: H)   // old 0 (reached from root 0) refers to young 1, nothing remembered:
    requires h.objs.len() == 2, !from(h, 0), from(h, 1), is_ref(obj(h, 0), 1), obj(h, 0).words[1] == AVal::Ref(1),
    ensures reachable(h, seq![AVal::Ref(0)], 1), !yreach(h, seq![AVal::Ref(0)], no_rem(), 1), !rs_ok(h, no_rem()),
```

Proof idea: on a path from the roots to a young object take the last old
object; it refers to the next (young) object, so it is remembered, and the
rest of the path is young.

### 1.4 The reduction

```rust
pub open spec fn shadow_obj(c: Ctx, h: H, o: AObj) -> AObj   // young references in reference slots -> null
pub open spec fn shadow(c: Ctx, h: H) -> H                   // young objects as they are, old ones shadowed

pub proof fn lemma_shadow_ok(c: Ctx, h: H)
    requires mheap_ok(c, h),
    ensures heap_ok(c, shadow(c, h)), shadow(c, h).loc == h.loc, shadow(c, h).addr == h.addr,
            shadow(c, h).objs.len() == h.objs.len(), forall|j| #[trigger] from(h, j) ==> obj(shadow(c, h), j) == obj(h, j),

pub open spec fn gathered(h: H, rem, g: Seq<AVal>, gk: Seq<(int, int)>) -> bool
    // g[i] is slot gk[i].1 of remembered old object gk[i].0, a young reference;
    // every young reference in a slot of a remembered old object is some gk[i]

pub proof fn lemma_minor_roots(c, h, rv, rem, g, gk, j)
    requires mheap_ok(c, h), rs_ok(h, rem), gathered(h, rem, g, gk), from(h, j), reachable(h, rv, j),
    ensures reachable(shadow(c, h), rv + g, j),

pub proof fn lemma_shadow_yreach(c, h, rvp, rvx, rem, g, gk, j)   // the converse
    requires mheap_ok(c, h), gathered(h, rem, g, gk), roots_among(rvp, rvx, g),
             from(h, j), reachable(shadow(c, h), rvp, j),
    ensures yreach(h, rvx, rem, j),
```

### 1.5 The minor statement and the reduction theorem

```rust
pub open spec fn minor_objs(h: H, rem: spec_fn(int) -> bool, st: St, rptr: *mut usize, rv: Seq<AVal>, rvp: Seq<AVal>) -> bool {
    let n = h.objs.len() as int;
    &&& st.addr2.len() == n
    &&& forall|j| 0 <= j < n ==> (from(h, j) && reachable(h, rv, j) ==> copied(st, j))       // reachable young: promoted
            && (copied(st, j) ==> from(h, j) && yreach(h, rvp, rem, j))                      // only young, only traced
    &&& forall|j| 0 <= j < n && !from(h, j) ==> st.addr2[j] == h.addr[j]                     // old do not move (and live(h, st, j))
    &&& forall|j| 0 <= j < n && live(h, st, j) ==> st.addr2[j] % 4 == 1
    &&& forall|j1, j2| ... live, live, j1 != j2 ==> st.addr2[j1] != st.addr2[j2]
    &&& forall|j, k| 0 <= j < n && live(h, st, j) && is_ref(obj(h, j), k) ==> val_live(h, st, obj(h, j).words[k])  // no dangling, REAL heap
    &&& forall|i| 0 <= i < rv.len() ==> wperm_ok(st.rp, i, rptr, i) && st.rp[i].is_init()
            && st.rp[i].value() == enc(st.addr2, rv[i]) && val_live(h, st, rv[i])
}

pub proof fn lemma_minor_objs(c: Ctx, h: H, rem, g, gk, st: St, rptr: *mut usize, rv, rvp, rvx, tn: int)
    requires mheap_ok(c, h), rs_ok(h, rem), gathered(h, rem, g, gk), roots_among(rvp, rvx, g),
             objs_core(c, shadow(c, h), st, rptr, rv + g, rvp, tn),
    ensures minor_objs(h, rem, st, rptr, rv, rvx),

pub proof fn lemma_minor_closed(h, rem, g, gk, st)   // the closure behind "no dangling" for old objects

// src/gscan.rs: the old objects after the write-back
pub open spec fn old_words_ok(oc, h, ol, op, a2) -> bool   // every word of every located old object == wval(obj(h, j), a2, k)
pub proof fn lemma_old_words(c, oc, h, ol, op0, op1, rem, g, gk, rp, rlen, a2)
    requires mheap_ok, old_ok, owords_ok(.., op0), rs_ok(h, rem), gathered(h, rem, g, gk), entries located,
             a2 keeps old addresses, scatter's postcondition (op0 -> op1), root words == enc(a2, g[i]),
    ensures old_words_ok(oc, h, ol, op1, a2),
```

"Unreachable young objects may be reclaimed": they are not `copied`;
"unreachable old objects stay until a full collection": `live(h, st, j)`
holds for every old `j` and `addr2` keeps its address. The copies' words
are `collected_objs`'s, which `collect_ip` proves for the shadow, whose
young objects are the minor heap's.

`rvp` in `collect_ip`'s statement is `fin_roots(rv + g, nodes)`: the root
array (real roots, then gathered values) followed by the finalizer nodes'
words; `roots_among(rvp, rv ++ node words, g)` holds by construction (stage
B instantiates it).

## 2. The executable pieces proved in stage A (`src/gscan.rs`)

The old space is given like the from-space: `OCtx { otab, oused, cdtab, no,
cbase, oss, ous, cds }` (old page starts, used words, the address of each
page's first card byte, i.e. the C++ `GcMetadata::remembered_set_for(page
start)`), the located old objects `ol: Map<int, (int, int)>`, the
permissions of every old page word `op` and of every card byte `cp`.
Preconditions bundled in `scan_ctx`: `ctx_ok`, `ftab_ok`, `fpages_ok`
(the young table, checked at run time by `check_ftab`), `mheap_ok`,
`ctab_ok`, `octx_ok`, `old_ok` (located, in place, disjoint), `owords_ok`
(the old words under the old map), `otiled` (`tail::tiled` for old pages:
objects and one-word fillers tile each page up to its used words),
`cshape`.

```rust
pub fn is_young(c: &Ctx, w: usize, Ghost(h), Ghost(v), Tracked(ftp)) -> (r: bool)
    requires ctx_ok(*c), ftab_ok(*c, *ftp), fpages_ok(*c), mheap_ok(*c, h), w == enc(h.addr, v), slot_ok(*c, n, v),
    ensures r == yref(h, v),                 // tag bit + binary search of the young page table

pub fn scan_obj(...) -> (ok: bool)            // one old object: card byte of its header; if dirty, append each young
                                              // slot value (root word rlen + i) and slot address (slot word i)
pub fn scan_page(...) -> (ok: bool)           // walk one old page from 0 to its used words over objects and fillers
pub fn page_clean(c, oc, cd, p, Tracked(cp)) -> (r: bool)
    ensures r ==> forall|q| 0 <= q < c.pw / 32 ==> cp[(p, q)].value() == 0u8,   // clean pages are skipped

pub fn gather(c: &Ctx, oc: &OCtx, rptr, rlen, rcap, sptr, Ghost(h), Ghost(ol), Tracked(ftp), Tracked(ctp),
              Tracked(otp), Tracked(oup), Tracked(cdp), Tracked(op), Tracked(cp), Tracked(rp), Tracked(sp))
              -> (r: (bool, usize, Ghost<Seq<AVal>>, Ghost<Seq<(int, int)>>))
    requires scan_ctx(..), otabs_ok(..), bufcap_ok(*old(rp), rptr, rlen, rcap, *old(sp), sptr),
    ensures  bufcap_ok(final ..), domains kept, forall|i| 0 <= i < rlen ==> final(rp)[i] == old(rp)[i],
             r.0 ==> r.1 == r.2@.len() && rlen + r.1 <= rcap
                 && bufs_ok(.., rem_bytes(ol, *cp), *final(rp), rptr, rlen, *final(sp), sptr, r.2@, r.3@)
                 && gathered(h, rem_bytes(ol, *cp), r.2@, r.3@) && slots_distinct(ol, r.3@),

pub fn scatter(c, oc, rptr, rlen, sptr, n, Ghost(ol), Ghost(gk), Tracked(rp), Tracked(sp), Tracked(op))
    requires .., sbuf_ok(*c, *oc, ol, gk, *sp, sptr, n), slots_distinct(ol, gk),
    ensures  forall|i| 0 <= i < n ==> final(op)[gslot(ol, gk, i)].value() == rp[rlen + i].value(),
             forall|key| !gslot_in(ol, gk, key) ==> final(op)[key] == old(op)[key], shapes kept,
```

`gather` returns `false` when the buffers are full (nothing else is
promised but the real roots and the buffer shapes): the glue then runs a
full collection instead.

**Why this is the right first executable piece** (instead of "copy/promote
one object"): in this architecture promotion is done by `collect_ip`'s
slide (already proved: every survivor at its destination with its words
under the new map, `collected_objs`), and the kept young pages are
relinked as old pages by the glue (no word moves). What is genuinely new
per object is (i) finding the remembered objects and their young slots
(the card scan), and (ii) updating an old referrer of a promoted object
(the write-back and `lemma_old_words`). Both are proved, at the
granularity of one object (`scan_obj`), one page (`scan_page`,
`page_clean`) and all pages (`gather`, `scatter`).

## 3. The write-barrier obligation

### 3.1 What the core has today [read]

- `view::Heap` keeps the card permissions (`CardBytes`) of every writable
  object in its type invariant (`card_ok(cards, card_address(addrs[id],
  bias))` for every `!ro` object).
- `card_index(obj) = (obj - HEAP_TAG) >> CARD_SIZE_LOG_2`; the card byte is
  at `card_index + remembered_set_bias` (wrapping); `card_marked(obj)` is a
  **closed** spec: that byte is `NEW_SPACE_POINTERS` (1).
- `write_barrier`, `set_field`, `set_element`, `array_copy` (n > 0) ensure
  `final.card_marked(obj)` and `final.card_marked(o) == old.card_marked(o)
  || card_index(obj) == card_index(o)` (marks only accumulate); allocation
  (`register_inline` and the allocators) keeps every mark.
- `Heap::set_word` (the unverified checked loop, `external_body`) requires
  only `obj & 3 == 1`: its body stores the word and the card byte, its
  contract says nothing.
- The running task's stack is written without a barrier; the C++ marks its
  card at 8 sites (study 1.2), so it is marked at every collection entry.

### 3.2 Does it imply preservation?

Yes for every verified store and for allocation: `proto_gen::
store_field_rs`, `store_element_rs`, `copy_elements_rs`, `lemma_rs_alloc`
prove, from the contracts above alone, that `proto_gen::rs_inv(h, yb)`
("every old (`id < yb`), writable object holding a young (`id >= yb`)
reference has its card marked") is kept **[proved, earlier study]**. What
the existing contract does **not** give: a place where `rs_inv` lives
between stores (today it would be a pre/postcondition of every handler),
`set_word`, the running stack, and the link from `card_marked` to the
bytes the collector reads.

### 3.3 The required change to `verified/core` (made in stage D, section 14)

1. `Heap` gains `ghost young_base: int` and the type-invariant clause
   `forall|i, j| 0 <= i < objs.len() && i < young_base && !objs[i].ro &&
   i != running_stack_id && 0 <= j < obj_vals(objs[i]).len() &&
   young_ref(young_base, obj_vals(objs[i])[j]) ==> card_marked(addrs[i])`
   (`proto_gen::rs_inv` minus the running stack). `young_base` is derived
   at `Heap::new` (the derivation point after every C++ call) as the
   number of objects at the last collection; every `&mut Heap` method
   keeps it (allocation appends, ids `>= young_base` are young).
2. `set_field`/`set_element`: call `write_barrier` **before**
   `write_word` (or inline both in one method), because with a type
   invariant the state between two `&mut self` calls must satisfy it. Same
   instruction count.
3. `set_word`'s trusted contract gains the model ensures of a store plus
   `card_marked(obj)` and "marks only accumulate" (its body already does
   both) so that the type invariant is kept; or the checked loop's four
   call sites move to the verified accessors.
4. An open lemma (or open spec) in `view.rs`: `card_marked(a) <==>` the
   card byte at `card_index(a).wrapping_add(bias)` is initialized and
   equal to `NEW_SPACE_POINTERS`, so the collector's derivation can state
   `rs_ok(h, rem_bytes(..))` from the core's `rs_inv` (with `cds[p] =
   (os(p) >> CARD_SHIFT).wrapping_add(bias)`, pages card-aligned).
5. The running stack: either the minor driver dirties its card itself
   before `gather` (it gets the stack's location; proved Rust, no trust,
   recommended), or the C++ convention stays and becomes a derivation
   clause.
6. Nothing changes in `gc_steps`, `heap_model_ok` or any handler proof: a
   minor collection is a spec collection as the spec stands
   (`proto_gen::lemma_partial_is_collection` **[proved, earlier]**).

Cost of the barrier on the device and hosts: unchanged (it exists): about
4 instructions per store, 0.1-1.9 % of all instructions (gc-stage1 2.3
**[measured]**); the change above moves no instruction except possibly the
store order. If generations stay off on the classic ESP32, a Kconfig could
compile the barrier out there (study decision 6.1; a core change and a new
epoch), not needed for correctness.

## 4. Design decisions

| Decision | Choice | Reasons |
|---|---|---|
| Targets | **Classic ESP32 (4 kB pages, ~100 kB)**: generations off; every collection is the full one (young = all pages; `collect_ip` as today) [superseded by later stages: the experimental device builds run generations there, DEVICE-GEN.md]. **SPIRAM** (4 kB pages, MB heaps): optional, for typical pauses. **Hosts** (32 kB pages, MB-GB heaps): on when the old space exceeds a threshold (e.g. 1 MB) | prototype: on small heaps C1 is 0.9-4x the whole-heap GC time, never the 1.5x better the study required; on 8-128 MB heaps minors of 0.05-1.3 ms and 0.3-0.8x total GC time [measured, gc-tail-nursery 4.5, 6]. The full collection stays the longest pause everywhere (230 ms at 128 MB) |
| Degenerate case | a minor with no old pages is exactly a full collection (`gather` scans nothing, `rv + g = rv`); a full collection is `collect_ip` on all pages | one code path; the device build can omit `gscan` |
| Young space shape | **whole pages** (the pages allocated since the last collection), page-aligned boundary: after any collection the next allocation opens a fresh page | the from-space of the proved collector is a set of whole pages (`ftab`, `in_from`, `loc`, `ip_pages`): `collect_ip` runs unchanged on the young pages. A mid-page boundary (study's tail nursery) needs an offset in mark/places/slide/`ip_pages`. Cost: at most one page tail per collection until the next full collection (under 3 % with a 1 MB young space of 32 kB pages) |
| Young size policy | hosts: `Y = clamp(old / 8, 32 pages = 1 MB, 128 pages = 4 MB)`; minor when the young pages reach Y or a page cannot be added; full when the old space exceeds the pending limit (2x live after the last full), on try-hard, or when a minor freed under 25 % of the young space | a nursery proportional to the old space avoids the quadratic growth pathology [measured, gc-tail-nursery 5.3]; 1-4 MB young: minors 0.3-1.3 ms (4 ms worst) [estimate from measurement] |
| Minor algorithm | in place: `collect_ip` on the young pages with the extended root array; kept young pages are appended to the old page list | reuse of the linked, proved collector; no to-space reserve, no page source (the Cheney alternative needs a reserve and the unlinked `PageSource`, a trusted contract without implementation) |
| Promotion | **en masse** (every survivor promoted at its first minor) | young space empty after every collection: `lemma_rs_empty_young`, cards clearable without obligation, no survivor space, no `PromotedTrack`, no `record_new_space_pointers`; premature promotion costs nothing measurable on large heaps (where generations are on) and 2-4x full collections on small ones (where they are off) [measured]. Aging later: keep the last kept page young (needs the collector to dirty the cards of old objects pointing into it: stage F option) |
| Card size and table | the existing `GcMetadata` remembered set: one byte per 32 words (128 B / 256 B), the card of the object's **header**, dirty = non-zero; per old page its first card byte (`cdtab`) | the core's barrier and the C++ already use it; header cards give per-object resolution (`rem_bytes`); `array_replace`'s `dest == source` skip is sound only with per-object cards (study (e)) |
| Card scan | per old page: card bytes first (`page_clean`, `pw / 32` bytes), a dirty page is walked from its start (tiled), objects with a dirty header card scanned | cost O(card bytes + objects on pages with a dirty card); the prototype saw 1-6 dirty cards per minor on large heaps [measured]. An object-start table (parse from the dirty card only) is a later optimisation, not needed |
| Full collection and cards | `collect_ip` over all pages; afterwards the glue clears the card bytes of the heap's pages | `lemma_rs_empty_young`: any card state satisfies the invariant when nothing is young; clearing is performance only (fewer dirty pages at the next minor) |
| Minor and cards | after a minor the glue clears the card bytes of the old pages (those it scanned suffice) | same lemma |
| Buffer overflow | root buffer of `rcap - rlen` entries (host: grown with the old space, e.g. 1/256 of its words, at least 4096); on overflow `gather` returns `false` and the glue runs a full collection | correctness never depends on the size; a pathological workload (huge old array of young objects) degrades to full collections |
| Finalizers | exactly `collect_ip`'s with from = young: a young key not marked is dead (QUEUE, FREE, DELETE as today); an old key is alive (`itrace::mlive`: `!from`), KEEP; nodes are passed for all keys | old garbage holding a young key keeps it (it is gathered if the old object's card is dirty, and the invariant says it is): conservative, collected at the next full collection. FREE (`gc_owns`) only for a young unmarked key, to which no kept object refers (`minor_objs`' closure) |
| Weak maps | hidden and zapped only when the map is young (`weak::hide_ok` requires `from(key)`); an old map is not hidden; its backing, if young and referenced from the old map (dirty card), is a gathered root, traced strongly; `weak::wchanged` changes from-space objects only, so old objects are untouched | allowed by `zapped` (the spec admits not zapping); the C++ scavenger also never zaps; large weak maps (`itrace::weak_large`) likewise only for young maps |
| Stacks | young stacks are shrunk by the minor (as today); old stacks are not touched | a shrink of an old object would be an old-object modification (not in the statement) |
| Running stack | the minor driver dirties its card (or scans it unconditionally) before `gather` | removes the C++ convention from the trusted base (section 3.3, item 5) |
| Proved Rust vs C++ glue | **Rust, proved**: `gather`, `page_clean`, `collect_ip` (unchanged), `scatter`, the driver (stage B), the running-stack card. **C++ glue (trusted)**: young/old page lists, the tables (`otab`, `oused`, `cdtab`), relinking kept young pages, sentinels and tops, clearing cards, buffer sizing, the policy, the fallback | the glue is list and table surgery the model-checked jobs can cover (section 6) |

## 5. Trusted base: proposals (nothing added in stage A)

- **T1, the minor entry derivation** (an extension of `entry::derive`, same
  shape, new clauses): E6 the old space: `octx_ok` (checkable at run time
  like `check_ftab`: alignment, used words, card range), `otabs_ok`, `ol`
  and `old_ok`, `owords_ok` (old page permissions with the old objects'
  words), `otiled`, `cshape`; E7 **the remembered-set invariant
  `rs_ok(h, rem_bytes(ol, cp))`**, justified by the core's barrier
  (section 3, proved once the core change lands), the running-stack card
  (proved in the driver), and the C++ primitives' stores (study (e):
  none of the 150 untrusted primitives writes a reference into an existing
  object without the barrier; for trusted processes it stays trusted; since `rem_bytes` covers only objects on old pages, the clause also says that the program heap holds no young reference, which holds because it is immutable and built before any process heap);
  E8 `mheap_ok` for the young and old pages and the program heap (replaces
  `heap_ok`); E9 the old objects' header permissions for `others_ok` come
  from `op` (moved into `Ro.others` for the `collect_ip` call and back:
  ghost plumbing, no new trust).
- **T2, after a minor** (an extension of `sandbox_gc_verdicts`): the C++
  appends the first `tn` young pages to the old page list in table order,
  writes their sentinels, frees the rest, opens a fresh page for
  allocation, and may clear card bytes of its own pages.
- **No new trusted primitive.** In particular no `PageSource`
  implementation (the in-place minor takes no page).
- **Old-page tiling (`otiled`)**: proposed as part of T1 like `tail::tiled`
  today; it can later be proved from `collect_ip`'s postcondition (kept
  pages are compacted, objects contiguous from offset 0) plus bump
  allocation, which removes it from T1 (stage C).

## 6. Plan for stages B-F

| Stage | Content | Modules / lemmas | Estimate |
|---|---|---|---|
| **B** | the minor driver `minor_collect`: `page_clean`/`gather` -> `collect_ip(young, rv + g)` -> `scatter`; its statement `minor_done` = `minor_objs` + copies' words + `old_words_ok` + `ip_pages` + `fin_done`, relative to weak processing | `gmin.rs`: permission plumbing (old header permissions into `Ro.others` and back; root array = real roots + buffer); **lemma: weak processing commutes with shadowing** (hide/weak/fin change young objects only: `hide_ok`, `wchanged`, `changed_ok`); instantiate `roots_among` for `fin_roots`; `lemma_minor_objs` + `lemma_old_words` to `minor_done` | 2-3 w |
| **B'** | the bridge to the spec: a minor is a `toit_spec::v2::gc::collection` | generalise `proto_gen::lemma_partial_is_collection` (live = program heap + old + copied) to the crate's minor statement; `rep` of the old objects after the write-back from `old_words_ok` | 1-2 w |
| **C** | VM integration behind a new option (`TOIT_SANDBOX_RUST_GC_GEN`, host first): `entry::derive_minor` (T1, written precisely, one derivation point), the C++ glue (young/old lists, tables, buffer, fallback, policy, card clearing), `TOIT_SANDBOX_GC_VERIFY` for minors, a differential test against the C++ tail-nursery prototype adapted to whole young pages and cards; prove `otiled` of kept pages | `entry.rs` (new derivation point), `src/sandbox_gc.cc`; `lemma_kept_tiled` from `slide`/`places` | 2-3 w |
| **D** | the core contract change of section 3.3 | `verified/core/src/view.rs` (type invariant, store order, `set_word`, card-byte lemma), the derivation at `Heap::new`; all core proofs re-run at both widths | 1-2 w |
| **E** | C++ primitives' card clauses for untrusted processes (study (e)): the card set in the VeriFast `heap` predicate, the barriered setters' ensures, one clause per class; ESBMC harnesses gain a card snapshot | `verified/cxx/annotated` model, 97 renderings, 11 harnesses | 2-4 w (most likely to slip) |
| **F** | measurements on hosts (and a SPIRAM board if available), policy tuning (young size, full trigger), aging option, nopanic size | | 1 w |
| | **total after A** | | **9-15 w** (by the planning rule; earlier rounds finished well under plan where the machinery existed) |

**Risks.**
1. Weak processing and shadowing (stage B): the existential `ip_done`
   names the hidden/weak/finalized heaps of the shadow; the minor
   statement must name those of the real heap. Every pass changes young
   objects only, so the lemma is mechanical but touches four predicates.
2. Old-page tiling: today's `collect_ip` postcondition does not state that
   kept pages are tiled; until proved, it is a derivation clause (as
   `tail::tiled` is for the copying collector's tail bound).
3. The bridge needs `rep` for old objects whose words changed: the
   existing `lemma_rep_vm` works per object from `obj_struct`; the old
   objects' new words are their old abstract words under the new map, the
   same shape as the copies'.
4. `rlimit`: the new proofs are small (all under 50 % of the limit); the
   driver composes large statements (`ip_done`) and may need spin-off
   provers as `inplace::lemma_ip_objs` does.
5. Buffer sizing: overflow falls back to a full collection (correct, but a
   policy cliff); a chunked minor is not possible with one `collect_ip`
   call.
6. The C++ primitives (stage E) for trusted processes stay trusted
   (primitive-class), as the study says; only untrusted processes get the
   full chain.

**Interpreter side.** No new barrier: the existing one (about 4
instructions per store: shift, add bias, byte store; 0.1-1.9 % of
instructions [measured]) is what the cards need, on the ESP32 and on hosts.
Section 3.3's change moves no instruction (store order only). The
running-stack card moves from 8 C++ sites to the minor driver (one byte
store per minor).

**Model-checked C++ glue jobs** (ESBMC, like the heap-accounting jobs):
(1) the minor's page-list surgery: the kept young pages appended to the old
list, the rest freed, the quota invariant `O + N + E <= max(M, 2 pages)`
unchanged (promotion moves no byte); (2) the table construction: `otab`,
`oused`, `cdtab` consistent with the old list (`cdtab[p] ==
remembered_set_for(otab[p])`), young table sorted (or checked); (3) card
clearing writes only the heap's own card bytes (no cross-heap write: the
exclusivity argument of `TRUSTED.md` section 8 extended to the remembered
set); (4) buffer growth and the fallback: an allocation failure leads to a
full collection with nothing written; (5) the fresh-page rule after every
collection (the young space starts page-aligned).

## 7. Checks (stage A)

- `verified/gc/check.sh`: Verus 64-bit and 32-bit: 571 verified, 0 errors
  each (521 + 50: gen 18, gscan 32); escape hatches unchanged (3 entries); 30 tests per width and no-panic
  as before (the new code is not linked into the VM or the no-panic
  entries).
- Resource limits: `gen` and `gscan` verify with `--rlimit 5` (half the
  default), i.e. no new function above 50 % of its limit.
- New files: `src/gen.rs`, `src/gscan.rs`, this document; `src/lib.rs`
  declares the two modules (not behind the bridge flag: they need neither
  the spec nor the core).

## 8. Stages B and B' (branch `gc/generational-stage-b`)

### 8.1 The driver (`src/gmin.rs`) [proved]

```rust
pub fn minor_collect(c: &Ctx, m: &MCtx, l: &LCtx, oc: &OCtx, rptr: *mut usize, rlen: usize, rcap: usize, sptr: *mut usize,
                     nptr: *mut usize, ncb: usize, nn: usize, tused: *mut usize,
                     Ghost(h), Ghost(ol), Ghost(rv), Ghost(nodes),
                     Tracked(st): Tracked<&mut St>, Tracked(ro): Tracked<Ro>, Tracked(mtp), Tracked(ltp), Tracked(mb),
                     Tracked(lw), Tracked(nm), Tracked(tup), Tracked(otp), Tracked(oup), Tracked(cdp),
                     Tracked(op): Tracked<&mut Map<(int, int), PointsTo<usize>>>, Tracked(cp), Tracked(sp))
                     -> (r: (usize, usize, Ghost<St>, Ghost<Seq<AVal>>, Ghost<Seq<(int, int)>>))
    requires  collect_ip's preconditions with mheap_ok(c, h) for heap_ok and others_rest(h, ol, ro.others) for
              others_ok (the program heap's header permissions; the old objects' are in op),
              octx_ok, otabs_ok, old_ok, owords_ok, otiled, cshape, rs_ok(h, rem_bytes(ol, *cp)), bufcap_ok,
    ensures   r.0 == MINOR_DONE ==> minor_done(*c, *oc, h, ol, rem_bytes(ol, *cp), r.2@, rptr, rv, r.3@, r.4@, nodes,
                                               *final(nm), ncb, nn, tused, r.1, *final(op)),
              r.0 != MINOR_DONE ==> st.fp, the node words, the old page words and the real roots unchanged,
              r.0 == MINOR_FULL ==> the new-top table and the line words unchanged too,
```

Steps: `check_ftab` (else `MINOR_BAD`); `gather` (else `MINOR_FULL`); the
old objects' header permissions are moved from `op` into `Ro.others`
(re-keyed by object id with vstd's `tracked_map_keys`), `collect_ip` runs on
`shadow(c, h)` with the root array `rv + g`, the permissions go back
(`lemma_invert`: the inverse of the injective location map); `scatter`.

```rust
pub open spec fn minor_done(c, oc, h, ol, rem, st, rptr, rv, g, gk, nodes, nm, ncb, nn, tused, tn, op) -> bool {
    &&& gathered(h, rem, g, gk)
    &&& ip_done(c, shadow(c, h), st, rptr, rv + g, nodes, nm, ncb, nn, tused, tn)   // pages, fates, weak maps, copies
    &&& minor_post(c, h, rem, g, st, rptr, rv, nodes, tn)                             // the minor statement after weak processing
    &&& old_words_ok(oc, h, ol, op, st.addr2)                                         // the old objects' words
}
pub open spec fn minor_post(c, h, rem, g, st, rptr, rv, nodes, tn) -> bool {
    exists|hm: H, nodesw: Seq<Node>| minor_objs(hm, rem, st, rptr, rv, fin_roots(rv, nodesw))
        && after_ok(c, h, hm)      // same loc, addr, length; mheap_ok; the old objects of h unchanged
        && collected_objs(c, shadow(c, hm), st, rptr, rv + g, fin_roots(rv + g, nodesw), tn)
        && nodesw: the nodes with their weak-map words
}
```

**Weak and finalizer processing commute with the shadow**
(`lemma_weak_young`, `lemma_unshadow`): hiding (`hide_ok`: only young
weak-map keys), the weak pass (`wchanged`: only hidden keys and young
arrays) and the finalizer pass (`changed_ok`: only young keys) change
young objects only. So the processed shadow `hf` has the shadow's old
objects, and `hm = unshadow(h, hf)` (young objects of `hf`, old ones of
`h`) is a minor heap with `shadow(c, hm) == hf`. `lemma_minor_post`
instantiates the reduction theorem `lemma_minor_objs` for `hm`
(`lemma_fin_roots_among`: the trace's roots `fin_roots(rv + g, nodesw)`
are real roots, node words, or gathered values).

**Full-buffer path**: `gather` returns `false` before anything but the
buffer words past the real roots and the slot buffer was written; the
driver returns `MINOR_FULL` with the heap, the real roots, the nodes, the
tables, the mark and line words untouched (and the old page permissions
unchanged), so the glue can run a full collection.

### 8.2 The differential test (`tests/collect.rs`)

- `random_minor_vs_whole`: 399 random generational heaps (64 or 128
  words per page, 2 or 4 cards per page, 3-162 objects split at random
  into old and young, stacks, strings, byte arrays, doubles, large
  integers, instances, tasks, arrays; cards of old objects with young
  references dirty, other cards dirty with probability 0, 1/5 or 1/2).
  Each heap is collected by `minor_collect` and, laid out without
  generations, by `collect_ip`. Checked: the young survivors are exactly
  the young objects reachable through young objects from the roots and
  the old objects; the kept young pages hold exactly them (parsed up to
  their tops, sentinels); every old object is at its address with its raw
  words unchanged and its young references updated consistently; every
  object the whole-heap collection keeps survives the minor one with the
  same words up to addresses; addresses distinct.
- `minor_buffer_full_changes_nothing`: buffers one entry too small:
  `MINOR_FULL`, every arena word and every real root unchanged.
- Mutation check (not committed): not dirtying the cards of old objects
  with young references makes `random_minor_vs_whole` fail at once.

### 8.3 The bridge to the spec (`src/gbridge.rs`) [proved]

**Does `gc_steps` admit a minor collection as it stands? Yes, no change.**
`gc_steps` is a chain of `collection`s; a `collection` is `zapped(ap, s,
s1)` (weak processing may leave every object unchanged) followed by a
renumbering whose live set holds the roots and the program heap and is
closed under references (`ren_ok`): nothing asks the live set to be the
reachable set. Keeping every old object, garbage included, is therefore
a collection. Proved for the crate's minor statement:

```rust
pub proof fn lemma_bridge_minor(ap, cb, s1, n0, c, h, rem, st, rptr, rv, rvp)
    requires mheap_ok(c, h), minor_objs(h, rem, st, rptr, rv, rvp), rep(s1.heap, h, cb),
             heap_model_ok(s1.heap, h.addr, cb), 0 <= n0 <= s1.heap.len(),
             forall|i| s1.heap[i].ro <==> i < n0,
             forall|i| 0 <= i < s1.heap.len() && from(h, i) ==> i >= n0,     // lemma_bridge: <==>
             ro_const of the program's roots and literals, state_live(s1, h, st),
    ensures  gcbridge::collected(ap, cb, s1, live_seq(h, st), st.addr2, n0),

pub proof fn lemma_spec_minor(ap, cb, s, s1, n0, c, h, rem, st, rptr, rv, rvp)
    requires zapped(ap, s, s1), (lemma_bridge_minor's hypotheses),
    ensures  collection(ap, s, s2) && gc_steps(ap, s, s2) && heap_model_ok(s2.heap, a2, cb)
             where s2 = renamed(s1, ren_of(live_seq(h, st)), back_of(live_seq(h, st))),

pub proof fn lemma_old_model(c, cb, s1, oc, h, ol, op, a2)   // the old objects in memory are the core's words under a2
```

`lemma_bridge` asks `from(h, i) <==> i >= n0` (from-space is the whole
process heap); the minor bridge needs only `==>`. This is the smallest
"change", and it is a new lemma, not a change to the spec or the core.

**What remained for B'** (done in stage B'' by a simpler route, section
10; the sketch below is kept for the record): from the minor heap `h`
representing the state `s` before the collection (`rep(s.heap, h, cb)`,
`obj_struct` of every object, `heap_model_ok(s.heap, h.addr, cb)`) and
`minor_done`, construct `s1` (the minor analogue of `bridge::
fin_state_w(ap, c, s, h, hm)`) with `zapped(ap, s, s1)`, `rep(s1.heap, hm,
cb)` and `heap_model_ok(s1.heap, hm.addr, cb)`; then `lemma_spec_minor`
applies to `hm`. The existing `lemma_fin_rep_w` proves exactly this for a
hide/weak/finalizer chain on the heap itself; ours ran on the shadow. The
transfer needs: (1) `hide_ok(c, h, unshadow(h, hs), ..)` (only young keys:
immediate); (2) `weak_ok` on the unshadowed heaps: a zapped young array's
`weak::backing`/`arraylet` chain in the shadow is one in the real heap (an
old object on the chain holds the same word in both, since a shadowed
slot holds the null object, which is no list, large array or array);
(3) `fin_done` on the unshadowed heaps: a dead key is unreachable from
`rv + g` in the shadow, hence (contrapositive of `lemma_minor_roots`, on
the processed heap, where `rs_ok` and `gathered` still hold) unreachable
from `rv` in the real heap; the fates depend on young objects and
`copied` only. Estimate 1 week.

### 8.4 Tiling of kept pages: does not fit (superseded: done in section 11)

`otiled` (E6) asks the old pages to be tiled by objects and fillers. After
`collect_ip` the kept pages hold the survivors at their destinations
(`dest::place_ok`: inside the pages, disjoint, order preserving, never
later than the source) up to `tused` (`slide::tops_ok`), but no clause
says the destinations leave no gap, and stack shrinking leaves one-word
fillers whose positions the statement does not name. Proving tiling needs
a density clause in the placement statement ("each destination is the
previous one's end, or the start of a page") and the filler positions in
`shrink::cimg`'s statement: a change to existing statements, which this
stage must not make. Proposal: add `dense` to `places::places`'s
postcondition (the placement loop computes exactly that) in a later
stage; until then `otiled` stays a derivation clause, like `tail::tiled`.

### 8.5 Checks (stage B)

- `verified/gc/check.sh`: all checks pass; Verus 589 verified, 0 errors at 64 and at
  32 bits (521 + 50 stage A + 18 stage B: gmin 14, gbridge 4); 32 tests per
  width (30 + the two minor tests); no-panic sizes unchanged (the new code
  is not linked into the VM or the no-panic entries).
- `gen`, `gscan`, `gmin`, `gbridge` verify with `--rlimit 5` at 64 and at 32
  bits (no function above 50 % of its limit, no spin-off or rlimit raise
  needed).
- No `assume`, `external_body` or trusted item added; escape hatches
  unchanged (3 entries).

### 8.6 Plan update

| Stage | Content | Estimate |
|---|---|---|
| B'' | the weak-processing transfer of 8.3, then `lemma_spec_minor` from the state before the collection | 1 w (**done**, section 10.1) |
| C | VM integration (derivation point `derive_minor` with E6-E9, glue, verify mode, difftest against C++), density clause for `otiled` | 2-3 w |
| D | core contract change (section 3.3) | 1-2 w |
| E | C++ primitives' card clauses | 2-4 w |
| F | measurements, policy | 1 w |

## 9. The trusted texts of the minor collection (in force 2026-12-19 to 2026-12-26; not in force since: the code was removed)

**In force since 2026-12-19 by independent review** (the owner's decision
of 2026-12-19: trusted texts go into force after an independent critical
review instead of his approval; reports under
`opentoit-sandbox-artifacts/`: `trusted-review/`, `trusted-review-2/`,
`trusted-review-3/`, `trusted-review-mutator/`, `trusted-review-package/`,
`trusted-review-aging/` (aging), `review-consolidated-3/`,
`review-pending-edits/`, `review-in-force/`, `review-split-promotion/`). The wording below is that
of the reviewed owner document (`trusted-texts-for-approval/README-current.md` sections 2 and 3,
with PENDING-EDITS applied), its optional parts in force: the aging sentences (with
`TOIT_SANDBOX_GC_AGE_PCT` > 0), the split sentences (with `TOIT_SANDBOX_GC_SPLIT` > 0) and the
combined modes' sentences (the `rust-minor-sweep[-all]` and `rust-minor-evacuate[-all]`
selections). T1 is the postcondition of the `external_body` function
`entry::derive_minor` (the crate's second derivation point, its body
`assume_new`s like `derive`'s) and its doc comment word for word
(`TRUSTED.md` section 11, `verified/TRUSTED.toml`); T2 is the
`[[assumption]]` `sandbox_gc_minor_verdicts` of `verified/CONTRACTS.toml`,
whose full text is the one below. Both are linked only into host VMs built
with CMake `TOIT_SANDBOX_RUST_GC_GEN` (default off). **Not in scope**: the
experimental device build (Kconfig `TOIT_SANDBOX_RUST_GC_EXPERIMENT`,
default off), whose measurement knobs no model-checker job compiles;
nothing here is claimed for it. Written in the style of `TRUSTED.md`
section 10 (the derivation point `entry::derive` and its clauses E1-E5)
and of `CONTRACTS.toml`'s `sandbox_gc_verdicts`. Corrected in section 17
after the first three reviews, and after the later ones in the owner
document.

Each clause says what backs it: **[checked]** a run-time check before
anything is read or written (if it fails, nothing changes and the C++ runs
a full collection, or stops the VM where said); **[proved]** a Verus
theorem (named), at 64-bit and 32-bit words; **[VeriFast]** a VeriFast
proof of C++ code; **[model-checked]** a bounded check by ESBMC over the
VM's real C++ functions (extracted from `src/`; section 16.2), with the job,
the word widths and the verdict ("0/470": 0 of 470 properties failed), the
slow-tier jobs' from the run of 2026-12-20 and 2026-12-21 on 93a24ebd6; a
count is that of the run that put its tag in force (later merges change it by
a few: in the fast tier of 2026-12-23, round 4a, most jobs have one property
more, 0 failed); **[tested]** the test suites
with the verify mode `TOIT_SANDBOX_GC_VERIFY=1`; **[reviewed]** argued
from the source only; **[assumed: H-...]** a named hypothesis of this
text, not proved: H-ROOTS-T (E1-E5 for trusted heaps, case T), H-CARDS-U
(E7, both cases) and H-CARDS-T (E7, case T).

### T1, the minor derivation point (`entry::derive_minor`) — in force 2026-12-19 to 2026-12-26; not in force since (removed)

> **The derivation point of a minor collection.** The C++ caller
> (`SandboxRustCollector::collect_minor`, src/sandbox_gc.cc; CMake `TOIT_SANDBOX_RUST_GC_GEN`,
> hosts only, default off; not the experimental device build `TOIT_SANDBOX_RUST_GC_EXPERIMENT`)
> runs a minor collection of a process heap that the proved collector
> collects. Two cases, which differ only in the backing of E1-E5 and of E7: **case U**, the heap
> of an untrusted (sandboxed) process (`TOIT_SANDBOX_GC=rust-inplace-minor` selects these heaps only, and
> so do `rust-minor-sweep` and `rust-minor-evacuate` (in a VM built with CMake `TOIT_SANDBOX_RUST_GC_GEN`
> and `_SWEEP` / `_EVACUATE`)); **case T**, the heap of a trusted process (the system process,
> a trusted container, the program `toit.run` runs: `TOIT_SANDBOX_GC=rust-inplace-minor-all`, `rust-minor-sweep-all`
> or `rust-minor-evacuate-all` selects every heap), which also
> rests on the named hypotheses H-ROOTS-T (E1-E5, below) and H-CARDS-T (E7). It hands over a
> process heap whose pages are split into the young pages (`ftab`, `nf >= 1` pages: the pages the
> heap took since the last collection that ran, the fresh page that collection kept among them if it
> kept one and, when the last collection that ran was a minor collection that kept its page young
> (with aging) or its last kept page young (with the split rule, `TOIT_SANDBOX_GC_SPLIT` > 0), that
> page, in address order) and the old pages (`otab`, `no` pages, in the
> protocol's order), and exclusive access to every word described below for the duration of the
> call. Its postcondition is `gmin::minor_collect`'s precondition but for two parts that the
> verified `entry::collect_minor` establishes before it calls `minor_collect` (Verus checks the
> call): `octx_ok`, by the run-time check `gentry::check_octx`, and the running stack's card, by
> `grun::mark_running`. Clauses E1-E5 are `entry::derive`'s (TRUSTED.md section 10, approved,
> with their backing there) — approved for the heaps of untrusted processes (case U). In case T
> they are assumed for trusted heaps too: **H-ROOTS-T**, root completeness (`sandbox_gc_roots`, E2
> and E4: no C++ reference into the heap outside the enumerated slots; the program heap refers to
> no process object), the heap's well-formedness between collections (E1) and exclusivity (E3)
> for the heap of a trusted process. Not proved, and not argued beyond the untrusted case.
> Evidence: the verify mode's whole-heap checks after every collection [tested]. In both cases
> E1-E5 apply with these changes: in E1, `mheap_ok` replaces `heap_ok` (objects outside the young
> pages may refer to young objects) and `others_rest` replaces `others_ok` (header permissions
> only for the objects that are on no page: the program heap); in E2 the root array has room for
> `rcap` words, the first `rlen` the roots of `sandbox_gc_roots`; in E3 the mark and line words
> are those of the young pages only; in E4 a callback node whose key is an object on an old page
> is handed over with the queued Toit kind (`KIND_TOIT_QUEUED`: its verdict is KEEP,
> `gfin::theorem_queued_keep` [proved]; the C++ keeps it in its own list) and a VM node whose key
> is an object on an old page is left out (the collector would DELETE it,
> `gfin::theorem_old_key_delete` [proved]; its key does not move and it has no lambda)
> [model-checked: `gen-glue-nodes`, the count and the array, with `is_old` a harness function of
> the key (slow tier: LP64 0/445, ILP32 0/445); the VM's `rust_gen_is_old`
> answers exactly "on an old page" from the sorted old starts alone: `gen-glue-is-old` (LP64
> 0/245, ILP32 0/245)]. New clauses:
>
> - **E6, the old pages.**
>   - `octx_ok` [checked: `gentry::check_octx`, which reads only the three tables]: at most 65536
>     old pages; the words per page a multiple of a card's 32 words; for each old page, its start
>     word-aligned and a page above it without overflow, its used words at most `pw - 1`, and
>     `cdtab[p] + pw / 32` without overflow. Nothing else of E6 is checked at run time.
>   - `otabs_ok`, the tables' permissions and contents: `otab[p]`, `oused[p]` and `cdtab[p]` are
>     old page `p`'s start, its used words and `GcMetadata::remembered_set_for(otab[p])`, for the
>     old pages in the protocol's order [model-checked: `gen-glue-old-tables` (LP64 0/295, ILP32
>     0/295), from the records `rust_gen_old_`, `rust_gen_used_`, which `rust_gen_relink` writes
>     after a minor collection (model-checked: `gen-glue-relink`, LP64 0/365, ILP32 0/366) and
>     `rust_gen_after_full` after a full one (model-checked: `gen-glue-full`, LP64 0/443, ILP32
>     0/449, one or two kept pages; its card clearing by the contract `gen-glue-cards` checks,
>     LP64 0/252, ILP32 0/252)]; the records are the page list's first `no` pages in order
>     [checked: the glue stops the VM ("the page list lost its old prefix")]; the old pages are
>     distinct pages of this heap, none of them young [reviewed: distinct chunks of the heap's page
>     list].
>   - `cshape`, the permission of every card byte of every old page: that
>     `remembered_set_for(otab[p])` is the published table's byte of the page's first card
>     [VeriFast: `heap/remembered_card.render`, `published_card_address`, with the layout check of
>     `CARD_SIZE_LOG_2`]; that the page's `pw / 32` card bytes exist [the metadata reservation:
>     `GcMetadata::set_up` commits a byte for every card of the reserved heap range, and on hosts
>     every page comes from that range: model-checked `gc-host-pages`; reviewed in
>     `cxx/annotated/README.md`, "The card clause"]; that nothing else accesses them during the
>     call [reviewed: as the heap's words, the exclusivity of TRUSTED.md section 8].
>   - `old_ok`: every object of the process heap that is not on a young page is located on an old
>     page (page, word offset), below the page's used words, at its address, and located objects
>     do not overlap. [reviewed, with checked and model-checked parts:] the old pages are the pages
>     the last collection that ran kept, with the used words it returned; when that
>     collection was a minor collection that kept its page young, the old pages and their used
>     words are those it was handed: it adds no old page and changes no entry of the records,
>     their count or their byte total [model-checked: `gen-glue-age`, group `aging_old` (LP64
>     0/470, ILP32 0/471, all six groups); reviewed: before `rust_gen_age`, `collect_minor` only
>     grows the record arrays (`rust_gen_old_reserve` may move the two arrays, copying their
>     entries: `gen-glue-old-reserve`, LP64 0/300, ILP32 0/301), and it returns right after an aging
>     one]; when it was a minor collection with the split rule, the old pages are those it was
>     handed, unchanged and in their order, with their used words, then its kept pages `0 .. tn - 2`
>     in table order with their new tops as used words [model-checked: `gen-glue-split`, group
>     `split_old` (LP64 0/538, ILP32 0/546); reviewed: before `rust_gen_split`, `collect_minor` only
>     grows the record arrays, and it returns right after a split one] (T2; [model-checked:
>     `gen-glue-relink` after a minor collection, `gen-glue-full`
>     after a full one]); since then allocation took young pages (the tail of a page kept
>     young included), with two exceptions, in both of which no minor collection runs: (a)
>     generations off (the last collection left the old space under `TOIT_SANDBOX_GC_GEN_MIN_KB`,
>     or a full collection could not grow the records, T2: the page list is the proved collector's
>     and the last kept page's tail is allocated into; `rust_gen_active` is false and changes only
>     at a collection that ran), (b) the tail of the last old page reopened where the fresh page
>     is not taken: `max_external_allocation()` leaves less than a page (the heap's limit, its
>     quota or the sandbox heap floor; on hosts also the test knob
>     `TOIT_SANDBOX_GC_GEN_TAIL_SKIP`), the proved collector's tables for a page more can't be
>     had (a sandboxed heap; a trusted heap takes the page without them), or the page provider
>     refused it (the system heap, or the trusted heaps' page pool) (`copying_allocate_slow`,
>     which sets `rust_gen_full_next_` in each case, cleared only after a full collection that
>     ran) [model-checked: `heap-quota-rust-gen-grow` (LP64, ILP32, ILP32-4k, ILP32-esp32;
>     ILP32-abi), in the configuration without `TOIT_SANDBOX_RUST_GC_EXPERIMENT`, from a state
>     with the window closed at the last old page's top (H-GEN-FRESH): every placement in that
>     tail sets the flag (mutants `-refused-not-owed`, `-tables-not-owed`, `-limit-not-owed`)
>     and no allocation clears it (mutant `-page-clears`); reviewed: these are the paths that
>     allocate into an old page; the C++
>     allocation `ObjectHeap::allocate_raw` -> `copying_allocate` takes young pages but for these
>     two (heap.h: "old space is never used"); the tail-chunk reopening `rust_tail_chunk_` is off
>     under generations; large objects never go to an old page in this mode]. `collect_minor`
>     refuses, before reading or writing anything, unless `rust_gen_minor_allowed`
>     (`!rust_gen_full_next_ && rust_gen_active()`) [checked]; a full collection that is skipped
>     keeps the flag and every other part of the generational state [model-checked:
>     `gen-glue-skipped` (LP64 0/354, ILP32 0/354), the skipped branch of `rust_gen_after_full`
>     only; model-checked in the configuration without the option: `gc-rebuild-*`, a collection
>     without its tables or without its first page changes nothing (on this line: `gc-rebuild-empty`
>     in four ABIs, `gc-rebuild/ILP32`, `gc-rebuild/ILP32-abi`; slow tier: `gc-rebuild/LP64` 0/1218,
>     `gc-rebuild/ILP32-esp32` 0/1209, `gc-rebuild-two` in four ABIs (LP64 0/1221, ILP32 0/1221,
>     ILP32-abi 0/1221, ILP32-esp32 0/1212), and the `gc-rebuild-sweep*` and `-evac*` jobs of
>     SWEEP.md 6.1 (e) and EVACUATE.md 9.8 (e)) (on its skip paths
>     `SandboxRustCollector::collect` differs with the option only by the test knob's
>     `|| rust_gen_take_test_skip()`; its other difference, storing `chunks_` and `tused_`, comes
>     after both skip points); reviewed: `TwoSpaceHeap::collect`'s sequencing with the option (the
>     pages taken since the last collection read before the collection and handed in,
>     `!collector.skipped()` handed in as `ran`)].
>   - `owords_ok`: the permissions of every word of every old page, holding the old objects' words
>     under the old address map [as E1's well-formedness of the heap, TRUSTED.md section 10].
>   - `otiled`: the old objects and one-word fillers tile each old page from offset 0 up to its
>     used words. When the last collection that ran returned, this was a theorem [proved:
>     `tiling::theorem_next_old_tiled` after a minor collection (the old pages after the write-back
>     with the kept young pages appended, from the old pages' tiling before it, `minor_done` and
>     the write-back's frame) (after a minor collection that kept its page young, the old
>     pages alone, with their used words, objects, places and sizes, and the words between objects
>     as after the write-back: `gage::theorem_old_tiled_aging` [proved]; in the debug configuration
>     of (ii) the verify walks may shrink stacks in place (the running one after the write-back, the
>     others before the call, the kept pages' after a full collection); the tiling then rests on
>     (ii)'s argument, not on this theorem) (after a minor collection with the split rule,
>     the old pages then kept pages `0 .. tn - 2`: `gpart::lemma_split_after` (`split_old_all`)
>     [proved]); `tiling::lemma_kept_otiled` after a
>     compacting full one; after a sweeping full collection
>     `gsweep::theorem_sw_next_minor`, after an evacuating one `gsweep::theorem_ev_next_minor`
>     (the old pages any selection of the table's pages that contains every page with a non-zero
>     new top, used words the new tops)]. What is derived here on top: (i) no word of an old page
>     has changed since in what an object's size depends on (`layout::lay`: the header's class
>     tag, word bits 1-4, and class id, bits 6 and up, through the class table; an array's length
>     word; the length bits of a string's word 1; for a byte array, whether word 1 is above
>     `usize::MAX / 2` (its top bit: external, `layout::ba_words`) and, when it is not, its value;
>     a stack's length word), and no filler word has changed [proved, for runs of the mutator's
>     step model (no located object changes its size, no filler word is written): the chain
>     theorems' tiling (`gmut::theorem_minor_chain` after a minor collection;
>     `gnext::theorem_chain_after_compaction`, `theorem_chain_after_sweep`,
>     `theorem_chain_after_evacuation` after a full one; `gmut::
>     theorem_minor_chain_aging` after an aging one, `gpart::theorem_minor_chain_split` after a
>     split one); carried into this derivation's numbering
>     of objects by `gnext::theorem_next_derivation`; reviewed: that the VM's steps are such steps,
>     and that this derivation and the chain's last state describe the same memory
>     (`gnext::embeds`)]. These change and the tiling does not read them: the header's finalizer
>     bit (word bit 5: `add_finalizer`, `remove_finalizer`, `MessageEncoder::take_buffer`'s
>     `clear_has_active_finalizer`), a string's hash code (the low half of word 1), an external
>     byte array's address and length (word 1 is `-1 - length`, so its top bit stays set:
>     `ByteArray::neuter` from `process_send`, `ByteArray::resize_external` from the socket, pipe,
>     file, TLS and crypto reads), and a stack's top. A stack's top bounds its reference slots
>     (`lay`'s `lo` is `sw + top`), so the card scan does read it: the derivation takes it at the
>     call (E1's well-formedness), and a moved top is harmless for the remembered set: a stack
>     other than `x` whose top moved since the last collection ran since, so it was the running
>     stack then, and it was marked when it stopped running (H-CARDS-U (b)); the slots between its
>     old and its new top are no longer reference slots, and a task writes such a slot before it
>     reads it again. (ii) No object changes its size in place between collections in this mode
>     (stacks are shrunk only by the C++ collectors' root walks, which do not run here; the proved
>     collector shrinks them itself), except in a `TOIT_DEBUG` build run with
>     `-Xshrink_stacks_a_lot` in verify mode: there the verify walks' `roots_do` shrink stacks in
>     place: `verify_minor_before` the old stacks but the running one (after the old tables were
>     built, before the call), `verify_minor_after` the running stack and the kept pages' stacks
>     (after the write-back, before the kept pages are recorded), and after a full collection
>     `verify_and_poison` and `verify_sweep` the kept pages' stacks (before `rust_gen_after_full`
>     records them); the tiling survives and the tables stay right, because the shrink fills the
>     freed words with one-word fillers, moves no header and changes no page's used words, and the
>     derivation takes the stack as it is at the call [reviewed; tested by hand, not in the gate,
>     for the shrinks in `verify_minor_before`, `verify_minor_after` and `verify_sweep` (not
>     observed in `verify_and_poison`): minor-test `shrink` in a 64-bit `TOIT_DEBUG` host build, the
>     verify mode's checks of tiling and remembered set; the writers of these words are gated:
>     `size-writers`]. (iii) The C++ hands the old pages over in the protocol's order (the previous
>     old
>     pages, then the kept young pages in table order (with aging: the previous old pages only; with
>     the split rule: the previous old pages, then the kept young pages but the last)) with the used
>     words the collection returned (with aging: those it was handed, unchanged [model-checked:
>     `gen-glue-age`, group `aging_old`]; with the split rule: those it was handed, then the new
>     tops of the promoted pages [model-checked: `gen-glue-split` (LP64 0/538, ILP32 0/546), group
>     `split_old`]) [model-checked:
>     `gen-glue-relink`, `gen-glue-full`, `gen-glue-old-tables`; checked: the old prefix].
> - **E7, the remembered-set invariant** `rs_ok_but(h, rem_bytes(ol, cp), x)` for the running
>   stack `x`: every old object other than `x` holding a reference to a young object in a
>   reference slot has a non-zero byte at the card of its header; `x`'s place is `(run_p, run_o)`
>   when it is on an old page and `run_p >= no` when it is no old object [model-checked:
>   `gen-glue-running` (LP64 0/254, ILP32 0/254)]. `collect_minor` then marks `x`'s card
>   (`grun::mark_running`, whose ensures say that no non-zero card byte becomes zero and that `x`
>   is remembered) and has `rs_ok`, `minor_collect`'s precondition [proved:
>   `grun::lemma_rs_running`]. Why the rest holds:
>   - when the last collection that ran returned, no object was young (T2: every survivor is on a
>     page that became old, and the card bytes cleared are the heap's own pages' only), so any
>     card state was a remembered set [proved: `gen::lemma_rs_empty_young`]; with the barrier
>     bullets below, this clause at the next minor collection, `minor_collect`'s `rs_ok` after
>     `grun::mark_running` and the old pages' tiling hold [proved, for runs of the mutator's step
>     model `gmut::vstep`: `gmut::theorem_minor_chain` after a minor collection, from its result
>     (the start heap `gmut::promoted_heap`, which the memory after the Rust write-back holds: its
>     ensures); after a full collection, from that collection's result and the old space the glue
>     hands over: `gnext::theorem_chain_after_compaction` (from `icollect::ip_done`; the start
>     heap's memory link proved), `gnext::theorem_chain_after_sweep` (from
>     `sweepst::sw_done`), `gnext::theorem_chain_after_evacuation` (from `evst::ev_done`) (for
>     these two the start heap's memory link is not proved: that the memory after a sweep or an
>     evacuation holds `gnext::swept_heap` is reviewed; the old space the glue hands over,
>     `gsweep::sw_next_old` / `ev_next_old`, is T2's combined-mode sentence: reviewed, no
>     model-checker job), each through `gmut::theorem_chain_nothing_young`; carried into this
>     derivation's numbering of objects (dead objects dropped, shrunk stacks' extra words ignored)
>     by `gnext::theorem_next_derivation`, which takes from this derivation E1 (`mheap_ok`), E6
>     (`old_ok`) and the running stack's place above, and an embedding `gnext::embeds` of this
>     derivation's view into the chain's last state]; that the VM's steps are such steps, and the
>     embedding [reviewed: the mapping of every store path, SMALLHEAPS.md 5.10, independently
>     reviewed in `trusted-review-mutator/`; the embedding's parts from E1, E6, E8 and the
>     mapping, SMALLHEAPS.md 5.11, by the authors and in `trusted-review-package/`]. The
>     embedding says:
>     - every object handed over at this call is a distinct object of the chain's last state
>       with the same layout, the same references in its reference slots, the same age (young or
>       old) and, when old, the same page and offset;
>     - every old object the chain locates is handed over;
>     - the running stacks agree (or the chain's is no old object);
>     - the old pages, their used words, their words below them and the card byte of each old
>       object's header are the same.
>
>     With the mapping it is one claim: the VM's run between the two collections is, step by
>     step, one sequence of `gmut::vstep`s from the proved start heap whose last state is the
>     heap handed over at this call;
>     or, after a minor collection that kept its page young, the young objects were that
>     collection's survivors (and objects allocated since): the collection changes no old object's
>     abstract words (their memory words after the Rust write-back are those words under the new
>     address map [proved: `gmin::minor_done`; that this memory holds the heap the chain starts
>     from, `gmut::aged_heap`: `gmut::theorem_minor_chain_aging`'s ensures]), so an old object
>     that refers to a young object after the collection referred to one at the card scan, and its
>     header's card was non-zero in the card bytes the scan read (`minor_collect`'s precondition,
>     after `grun::mark_running`); the collection's glue cleared no card byte after the scan (T2);
>     the steps since kept the invariant, so that it holds at the next minor collection, and after
>     `grun::mark_running` `minor_collect`'s `rs_ok` holds, and the old pages stay tiled [proved:
>     `gmut::theorem_minor_chain_aging`, for runs of `gmut::vstep`; in this derivation's numbering
>     by `gnext::theorem_next_derivation`]; [tested: the verify mode checks this invariant, the
>     running stack included, after every minor collection that kept its page young
>     (`verify_minor_aged`)]; or, after a minor collection with the split rule, the young objects
>     were the survivors on the page kept young (and objects allocated since): the collection
>     changes no old object's abstract words, so an old object that refers to one of them after the
>     collection held a young reference at the card scan, in a slot the card scan gathered
>     (`gage::theorem_aging_remembered`), and its header's card was non-zero in the card bytes the
>     scan read; the glue left every card byte of that slot's page as it was (T2: the keep test); a
>     promoted survivor that refers to one lies on a promoted page, all of whose card bytes the glue
>     set (T2); the steps since kept the invariant, so that it holds at the next minor collection,
>     and after `grun::mark_running` `minor_collect`'s `rs_ok` holds, and the old pages (the
>     promoted ones included) stay tiled [proved: `gpart::theorem_minor_chain_split`, for runs of
>     `gmut::vstep`; in this derivation's numbering `gpart::theorem_minor_chain_split_next`];
>     [tested: the verify mode checks this invariant, the running stack included, the promoted
>     pages' card bytes and the page list after every minor collection with the split rule
>     (`verify_minor_split`; ctests `minor-test.toit-*-split-*`)];
>   - objects allocated since are young, or lie in an old page's tail while no minor collection
>     may run (E6, `old_ok`), so a new object needs no mark;
>   - every store of a reference into an existing object since went through a barrier that marks
>     the card of the object's header:
>     - by the verified core (format 2; trusted and untrusted programs alike, the unchecked mode
>       of trusted programs included: every store into a heap object is a mutator of `view::Heap`)
>       [proved: the reference stores mark the card of the written object unconditionally:
>       `Heap::set_field` and `Heap::set_element` ensure `final(self).card_marked(obj)`
>       (verified/core/src/view.rs, in each function's ensures), `Heap::array_copy` ensures `n != 0
>       ==> final(self).card_marked(dst)` (also when `dst == src`), each with "no other mark
>       changes but that card"; `Heap::lemma_card_byte` makes `card_marked(obj)` the byte at
>       `card_index(obj) + bias`, the C++ card of the object's header (`remembered_card.render`);
>       the blob stores (`set_byte_at`, `content_set`, `content_copy`, `content_fill`,
>       `set_string_hash_field`) ensure that the bias and every card byte stay; inline allocation
>       keeps every mark; the core reads a mark as the byte `NEW_SPACE_POINTERS` (1), the chain
>       theorems as a non-zero byte: on card bytes that are 0 or 1 the two agree
>       (`gnext::lemma_cards01`, `gnext::lemma_vstep_ones`), and every writer of a card byte
>       writes 0 or 1 [reviewed: the core's barrier and `set_word` write `NEW_SPACE_POINTERS`,
>       which the layout check ties to the C++ constant; `GcMetadata::insert_into_remembered_set`
>       writes `NEW_SPACE_POINTERS`; `mark_running` writes 1; with the split rule
>       `rust_gen_set_cards` writes `NEW_SPACE_POINTERS` on the promoted pages; the clearing writes
>       `NO_NEW_SPACE_POINTERS` (0); a new card table is zero pages; also the default C++
>       collectors' scavenge and mark-sweep (1 and 0), which never run on these heaps]; that the
>       type invariant
>       `rs_held` holds for every young boundary adds nothing to this (stage D); the checked
>       loop's stores go through `Heap::set_word`, whose body marks the card (its contract is a
>       trusted text, in force since 2026-12-19, in `verified/core/TRUSTED.md`)]; the running stack is
>       written without a barrier and is `x` above;
>     - case U, by the C++ code an untrusted process reaches [assumed: **H-CARDS-U**: between two
>       collections that ran, (a) a store by that code that puts a reference into a reference
>       slot of an existing object marks the card of the object's header (by the end of the C++
>       call that made the store: the set-up sites write a stack, then mark it), unless every
>       reference to a young object that the object holds in a reference slot afterwards it held
>       in one of its reference slots before (a copy within the object: `array_replace` with
>       `dest == source`, which the C++ primitive does not mark; reached only by trusted programs
>       on the checked loop); (b) the core writes only the running task's stack without a
>       barrier, and that stack has its header's card marked before the core writes another
>       stack: at a task switch (`Interpreter::v2_task_transfer`, src/interpreter_v2.cc 190), at
>       every exit from the core (228), before a collection (`v2_gc`, 326), before a C++
>       primitive (565) and again after a collection in its retry (547), and at stack growth
>       (456); when a collection runs inside a stack growth after that mark (and may clear it,
>       T2), the old stack is either replaced by the new one and not written again, or, when the
>       growth fails for want of memory (`TOIT_V2_OUT_OF_MEMORY`), stays the running stack (the
>       core throws on it) and is marked again when it stops running; (c) no card byte of an old
>       page that is non-zero becomes zero]. Its primitive part is proved per primitive in
>       `verified/CONTRACTS.toml` `[prim_cards]`, for all 150 primitives of the untrusted set (none
>       open): the card clause "every object of the heap before the call whose reference words
>       the call changed has its header's card marked, and no card byte was cleared" by VeriFast
>       for 97 bodies (`carded` with `marks_kept` over the card table for the 8 copy-on-write
>       writers, `refs_kept`, no reference written into an existing object, for 89), by ESBMC,
>       bounded, for 11 (task_transfer's `card:` group; 10 that write no such reference), and 42
>       are ports to Rust that never fall back (the core's stores), under the hypothesis `covered`
>       of those proofs (every heap object's header card is in the table: the metadata reservation
>       above). The 42 ports replace their C++ primitive on the verified loop [proved:
>       `rarrays::rust_primitive_r`'s ensures], and an untrusted program runs only on the verified
>       loop: one the launch verifier did not accept is refused, with or without the checked loop
>       (primitive_programs_registry.cc 157-187, `ProcessGroup::create` process_group.cc 74-92)
>       [reviewed]; so for case U those 42 C++ bodies never run (the approved `[unreachable]`
>       table). What stays assumed of H-CARDS-U: the ESBMC jobs beyond their bounds, and the VM's
>       own stores between primitives [reviewed: the stack sites of (b); `Task::set_stack` goes
>       through `Instance::at_put`; `at_put_no_write_barrier` is used only on fresh objects;
>       finalizer and weak processing write malloc'd nodes, null or tombstones; messages decode
>       into fresh objects; (c): the C++ clears card bytes only in the collectors' glue
>       (`rust_gen_clear_cards`) and when a page is given to a space (`Chunk::set_owner`,
>       `initialize_metadata`), and no page of a live heap is given to a space between
>       collections].
>     - case T, additionally, by every other C++ path of a trusted process [assumed:
>       **H-CARDS-T**: the trusted-only primitives (outside the 150) and the trusted services' C++
>       keep (a) and (c) of H-CARDS-U, and nothing writes a reference to a process-heap object into
>       the program heap; (b) is the same code for trusted processes (on the checked loop, used
>       for a trusted program only when `TOIT_TRUSTED_CHECKED_LOOP` is set (hosts), every primitive
>       is the C++ one, the 42 ports' C++ bodies included [reviewed: `array_at_put` and `list_add`
>       store through `Array::at_put` and `Instance::at_put`, which mark; `array_replace` marks
>       `dest` unless `dest == source`, (a)'s exception; the others store no reference or only
>       Smis])]. The C++ format-1 interpreter is not part of it: the proved collector, and with
>       it every minor collection, collects only the heaps of format-2 programs
>       (`sandbox_copying_gc_wanted`, src/sandbox_gc.cc: every `rust-*` selection requires
>       `program()->is_format2()`), so no heap a minor collection collects is written by the
>       format-1 interpreter. Not proved. Backing: a sample of 11 stores of references, 9 of them
>       trusted-only (the second review of these texts: `file.stat`, `pipe`, `udp.receive` into an
>       existing argument array, TLS internals, a crypto key pair, the Linux GPIO chip and line
>       information, the terminal size, the programs registry, `process_messages`; and two that
>       are not trusted-only: `list_add`, a port of the untrusted set that never falls back on the
>       verified loop, and `fast_at`'s put, which serves `list_add` and the format-1 interpreter)
>       all store through `Array::at_put` or `Instance::at_put`, which mark the header's card, or
>       into fresh objects: a sample, not an inventory; the default C++ generational collector
>       relies on the very same card marks for every trusted heap (a store that missed the barrier
>       is a defect of the default build too); the verify mode `TOIT_SANDBOX_GC_VERIFY=1` checks
>       the invariant itself before every minor collection and stops the VM naming the object and
>       slot (the card half only: it walks the old pages, not the program heap, so it does not
>       check that no process reference was written into the program heap), and the minor-mode
>       test runs found no violation [tested: evidence, not proof].
>   - the program heap holds no young reference: case U, it is immutable for an untrusted process
>     [reviewed: the core's stores require `!ro`, the copy-on-write writers refuse the program
>     heap (`in_program_heap`), the C++ `array_replace` refuses it (`on_program_heap`)]; case T,
>     part of H-CARDS-T.
> - **E8, the young table is sorted and the young pages are the from-space** (as E1 for `ftab`)
>   [checked: `space::check_ftab` in `minor_collect`: word-aligned starts, each page in the address
>   space with room above it, sorted and disjoint; model-checked: `gen-glue-young-table` (LP64
>   0/316, ILP32 0/316), the table holds exactly the page list's pages after the old ones; checked:
>   the glue stops the VM on a chunk that is not one page].
> - **E9, the buffers.** `bufcap_ok`: the root array's words `rlen .. rcap` and the slot buffer's
>   `rcap - rlen` words with their permissions, distinct from every other word described
>   [reviewed: slices of one malloc'd table, `TwoSpaceHeap::rust_gen_tables_`, cut in sequence;
>   model-checked: a failed growth leaves the tables as they were, `gen-glue-reserve` (LP64 0/260,
>   ILP32 0/261)].
>
> What the C++ does with the results is the assumption `sandbox_gc_minor_verdicts` (T2).

### T2, after a minor collection (`sandbox_gc_minor_verdicts`) — in force 2026-12-19 to 2026-12-26; not in force since (the name now denotes a different text, verified/CONTRACTS.toml)

> **sandbox_gc_minor_verdicts** (the C++ side of a minor collection of a process heap,
> `TOIT_SANDBOX_RUST_GC_GEN` on hosts, not the experimental device build
> `TOIT_SANDBOX_RUST_GC_EXPERIMENT`; both cases of T1). On `MINOR_DONE` with `tn` young pages
> kept
> (`1 <= tn <= nf` [proved: `collect_minor`'s ensures; checked: the glue stops the VM on more]),
> the C++ does what `sandbox_gc_verdicts` says for a collection, with the young pages in the role
> of the heap's pages (for a trusted heap, case T, under T1's H-ROOTS-T: `sandbox_gc_verdicts` and
> `sandbox_gc_roots` were approved for the collection of untrusted heaps only):
> - it writes the roots back into their slots, in `iterate_roots`' order [reviewed: the
>   whole-heap glue's loop];
> - it acts on the node verdicts once each [model-checked: `gen-glue-apply`
>   (`rust_gen_apply_verdicts_of`, bounded: one registered callback node (`CXXV_NC=1`), one queued
>   node and up to two VM nodes, keys old or young; ILP32 0/759; LP64 0/759, slow tier; `is_old`
>   there is a harness function of the key, and the VM's
>   `rust_gen_is_old` is one: it reads only the sorted old starts and answers exactly "on an old
>   page", `gen-glue-is-old`) and, for the callback nodes' path it shares with the whole-heap
>   collection (`rust_gc_apply_callback_verdicts`, the same for old and young keys), the
>   whole-heap families `gc-nodes-array`, `gc-nodes`, `gc-nodes-wide`]: a callback node whose key
>   is old got KEEP (T1's E4) and stays in its list with its lambda at the new address; a VM node
>   whose key is old was left out of the array and stays registered, untouched;
> - it writes the chunk-end sentinel at each kept young page's new top (below the page's last
>   word; the glue stops the VM otherwise) and clears the mark bits of every young page
>   [reviewed];
> - it relinks the page list: the old pages in their order, then the `tn` kept young pages in table
>   order, which become old pages with their new tops as used words; if `tn < nf`, young page `tn`
>   is kept empty as the fresh page (a sentinel at its start, appended as the only young page, the
>   allocation window over all of it; its card bytes cleared, below); the young pages from
>   `tn + 1` on are freed, each exactly once; the heap gains no page [model-checked:
>   `gen-glue-relink` (LP64 0/365, ILP32 0/366), `gen-glue-fresh` (LP64 0/342, ILP32 0/342)].
>   With aging, when `tn = 1` and the kept page's new top is at most
>   `TOIT_SANDBOX_GC_AGE_PCT` % of a page (the percentage capped at 50), the kept page instead
>   stays young: the page list is the old pages, unchanged and in their order, then it; the old
>   records (`rust_gen_old_`, `rust_gen_used_`, `rust_gen_old_count_`, `rust_gen_old_bytes_`)
>   unchanged; the allocation window over it from its new top to its end, with no current chunk
>   and no reopened tail (there is no fresh page; in the stress test mode,
>   `TOIT_SANDBOX_GC_STRESS`, `copying_cut_window` may cut the limit within the page); the other
>   young pages freed, each exactly once, the kept page not; otherwise nothing of this happens and
>   the split rule's sentence or, when it does not apply either, the text without aging applies
>   [model-checked: `gen-glue-age` (LP64 0/470, ILP32 0/471; up to
>   2 old and 3 young pages), groups `aging_when`, `aging_relink`, `aging_window`, `aging_old`];
>   With the split rule (`TOIT_SANDBOX_GC_SPLIT` = X > 0), when aging does not keep the page and the
>   last kept page's new top is below X % of a page (X capped at 50; any `tn >= 1`), kept pages `0
>   .. tn - 2` become old pages as without aging (appended to the old records after the old ones, in
>   table order, with their new tops as used words, the old pages' byte total grown by those tops)
>   and kept page `tn - 1` stays young as with aging: the page list is the old pages, unchanged and
>   in their order, then kept pages `0 .. tn - 2` in table order, then kept page `tn - 1`; the
>   allocation window over it from its new top to its end, with no current chunk and no reopened
>   tail (there is no fresh page; in the stress test mode `copying_cut_window` may cut the limit
>   within the page); the young pages from `tn` on are freed, each exactly once, no kept page; the
>   heap gains no page [model-checked: `gen-glue-split` (LP64 0/538, ILP32 0/546, ILP32-4k 0/546; up
>   to 2 old pages in either protocol order and 3 young pages), groups `split_when`, `split_relink`,
>   `split_old`, `split_window`] [reviewed: `collect_minor` decides aging first, then the split,
>   with the same predicates]; the next sentence and its jobs apply without aging and without the
>   split rule only; without a fresh page it closes
>   the allocation window at the last old page's top, so that the next allocation takes a new
>   page in `copying_allocate_slow`, where the heap's limit and the sandbox floor apply; when
>   that page is not taken (`max_external_allocation()` below a page (on hosts also the test
>   knob `TOIT_SANDBOX_GC_GEN_TAIL_SKIP`), the proved collector's tables for a page more refused
>   (a sandboxed heap; a trusted heap takes the page without them), or a refusal by the system
>   heap or the page pool) and the object with its sentinel fits the last old page's tail, the
>   allocation goes on in that tail and the next collection is a full one (T1's E6 (b));
>   otherwise the allocation fails as without generations (null: a collection, and after the
>   GC-and-retry protocol's try-hard attempt a refusal) [model-checked: `gen-glue-fresh`;
>   `heap-quota-rust-gen-grow` (LP64, ILP32, ILP32-4k, ILP32-esp32, ILP32-abi; without
>   `TOIT_SANDBOX_RUST_GC_EXPERIMENT`; from H-GEN-FRESH states), mutants
>   `heap-quota-rust-gen-no-reopen`, `-tables-no-reopen` (four widths)];
> - it writes card bytes of the heap's own pages only (no other heap's: the exclusivity argument of
>   TRUSTED.md section 8 extended to the remembered set), and only clears them except with the split
>   rule: without aging and the split rule, it clears the old pages that had a dirty card, the
>   promoted pages, the fresh page [model-checked:
>   `gen-glue-cards` (LP64 0/252, ILP32 0/252), the clearing of one page (`rust_gen_clear_cards`
>   writes exactly that page's card bytes); reviewed: `collect_minor` calls it for exactly these
>   pages, all of them pages of the heap's list]; with aging: none, it writes no card
>   byte (a young page's card bytes are not read; they are cleared when the page becomes old by a
>   promotion without the split rule or by a full collection, or becomes the fresh page, and set
>   when the split rule promotes it, and re-initialised when a freed page
>   is given to a space again) [model-checked: `gen-glue-age`, group `aging_cards`: `rust_gen_age`
>   writes no card byte of the old pages, the kept page, the freed pages or their neighbours;
>   reviewed: nothing else in `collect_minor` after the card scan clears a card byte (it marks one
>   only in the debug configuration of T1's E6 (ii): a stack the verify walk shrank)]; with the
>   split rule: on each old page (the old records before the collection) it leaves every card byte
>   as it is when a gathered slot of that page holds, after the write-back, a tagged word (`w % 4 ==
>   1`) whose address `w - 1` lies on the page kept young below its new top, and otherwise clears
>   that page's card bytes (a page clause, which implies `gpart::split_cards_ok`; that one only
>   requires each non-zero card byte of such a page to stay non-zero); it sets every card byte of
>   every promoted page to `NEW_SPACE_POINTERS` (1; `gpart::promo_cards` needs non-zero); it writes
>   no card byte of the page kept young, of the freed pages or of any other page [model-checked:
>   `gen-glue-split` (LP64 0/538, ILP32 0/546), groups `split_cards_ok` (with the keep bytes any),
>   `split_clear`, `promo_cards`, `split_frame`; `gen-glue-split-keep` (LP64 0/279, ILP32 0/279; up
>   to 2 old pages and 3 entries), groups `keep_ok`, `keep_exact`: the keep bytes are set exactly
>   for the pages of the entries that qualify, and `keep_reads`: the keep test changes no word of
>   the old pages, of the slot buffer or of the sorted page starts; `gen-glue-split-set-cards` (LP64
>   0/245, ILP32 0/245): exactly the page's card bytes,
>   each non-zero]. It learns the gathered slots from the slot buffer it zeroed before the call:
>   entries `0 .. n - 1` up to the first zero word (at most the buffer's `room` entries), each the
>   address of a gathered slot on an old page [proved: `gmin::minor_collect`'s postcondition on
>   `MINOR_DONE`, `gscan::sbuf_post` (asserted again in `entry::collect_minor`): the `n` gathered
>   entries fit the slot buffer's `rcap - rlen` words, words `0 .. n - 1` are the gathered slots'
>   addresses (`gscan::sbuf_ok`), none of them 0, and the words from `n` on are those the glue
>   handed over; `gpart::lemma_split_keep_cards`: if those words were zero before the call, the
>   words the keep test takes as entries (those before the first zero word, at most `rcap - rlen`)
>   are exactly words `0 .. n - 1`, and if the card bytes satisfy the keep test page by page
>   (`gpart::keep_cards_ok`), they satisfy `gpart::split_cards_ok`; that the C++ satisfies
>   `keep_cards_ok` is what `gen-glue-split-keep` and `gen-glue-split` check together, within their
>   bounds; reviewed: the glue zeroes the `rcap - rlen` words before every call when X > 0]; it
>   reads them right after the call returns, before the roots are
>   written back and before the verify walk, which may shrink an old stack in place (T1's E6 (ii))
>   [reviewed: the order in `collect_minor`]; this drops no needed mark: without aging and the split
>   rule because after the collection no object is young (every survivor is on a kept page, now
>   old); with aging because it clears none; with the split rule because the only young survivors
>   are on the page kept young, an old object that refers to one held a young reference at the card
>   scan in a slot that was gathered (`gage::theorem_aging_remembered`), so its page keeps its card
>   bytes, and a promoted survivor's page has every card byte set [proved:
>   `gpart::theorem_minor_chain_split` with `m = tn - 1`];
> - it changes no word of an old page below its used words, except the debug shrink of T1's E6
>   (ii), which `verify_minor_after`'s walks do too (one-word fillers, no header moves); at or above
>   them it writes only chunk-end sentinels: at the kept pages' new tops, and `SemiSpace::flush`'s
>   at the allocation top, which is the last old page's top when the window was closed there
>   [reviewed] (with aging, the code that keeps the page young reads and writes no page
>   word [model-checked: `gen-glue-age`: its pages have no memory behind them, ESBMC's pointer
>   checks]) (with the split rule, the code that relinks the pages and writes the card bytes reads
>   and writes no page word [model-checked: `gen-glue-split`: its pages have no memory behind them];
>   the keep test reads the gathered slots' words, and writes none [model-checked:
>   `gen-glue-split-keep`, group `keep_reads`: `rust_gen_split_keep` changes no word of the old
>   pages, of the slot buffer or of the sorted starts]).
>
> On `MINOR_FULL` (the root buffer filled up) and `MINOR_BAD` (a table failed its run-time
> check), and when the glue's tables or old-page arrays cannot grow or `collect_minor` refuses
> (T1's E6), nothing of the heap changed but, possibly, the card byte of the running stack's header
> (marked: marks only over-approximate) and `flush`'s sentinel at the allocation top [proved:
> `minor_collect`'s frame; model-checked: a failed growth leaves the tables and the records as they
> were, `gen-glue-reserve`, `gen-glue-old-reserve` (LP64 0/300, ILP32 0/301); reviewed:
> `collect_minor`'s early returns come before any write but `flush`]. The C++ then runs a full
> collection (`toit_gc_collect_inplace` over all pages, young and old, or the sweep
> or the evacuation the combined modes' policy chooses) before the allocation is retried. After a
> full collection that ran, the kept pages are the old pages in table order with their new tops and
> their cards cleared, and the young space is empty and starts on a fresh page: the spare page the
> collection kept (its cards cleared; the window over the empty spare page:
> `SandboxRustCollector::collect`, as `sandbox_gc_verdicts` states it, model-checked without the
> option by `gc-rebuild-*`), or the window closed at the last old page's top; after a
> sweep or an evacuation (`toit_gc_collect_sweep`, `toit_gc_collect_evacuate`), the pages with a
> non-zero new top are the old pages in table order with their new tops and their cards cleared;
> the page of top 0 that `apply_sweep` kept, if any, is the fresh page (its cards cleared);
> otherwise the window is closed at the last old page's top [model-checked, bounded:
> `gen-glue-full-sweep` (LP64, ILP32) and, with the VM's `TwoSpaceHeap::collect`, `gc-rebuild-gen-*`
> (slow tier), GENSWEEP.md 7.2; reviewed beyond]; with generations off (the
> old space under `TOIT_SANDBOX_GC_GEN_MIN_KB`) the window and the reopenable tail stay as the
> proved collector left them; without room for the records generations go off for the heap
> [model-checked: `gen-glue-full`, `rust_gen_after_full`'s recording branch over one or two kept
> pages with or without the spare page, the card clearing by the contract `gen-glue-cards`
> checks, the records' growth, and its failure (generations then off: mutant
> `gen-glue-full-room`), included; `gen-glue-fresh`, `rust_gen_fresh_page`]. A full collection that
> is skipped (its tables or the heap's first page cannot be had) changes nothing, the generational
> state included (in the stress test mode, `TOIT_SANDBOX_GC_STRESS`, `copying_cut_window` may
> still move the allocation limit within the current page, never into an old page's tail)
> [model-checked: `gen-glue-skipped`, the skipped branch of `rust_gen_after_full` only;
> model-checked in the configuration without the option: `gc-rebuild-*` (see T1 E6 `old_ok` for
> which ran on this line), a collection without its tables or its first page changes nothing;
> reviewed: `TwoSpaceHeap::collect`'s sequencing with the option].
>
> **The policy obligation.** No minor collection runs while an old page holds an object allocated
> after the last collection that ran (T1's E6, `old_ok`): allocation takes young pages except
> while generations are off and in the tail of the last old page reopened where the fresh page
> is not taken (`max_external_allocation()` below a page: the heap's limit, quota or the sandbox
> floor; the proved collector's tables for it refused (a sandboxed heap; a trusted heap takes
> the page without them); or a refusal by the system heap or the page pool), which sets
> `rust_gen_full_next_`; that flag is cleared only after a full collection that ran,
> `rust_gen_active` changes only at a collection that ran, and `collect_minor` refuses unless
> `rust_gen_minor_allowed` [checked: `collect_minor`'s first test; model-checked: the flag
> survives a skipped full collection and `rust_gen_minor_allowed` then refuses
> (`gen-glue-skipped`), `rust_gen_after_full` clears it only when the collection ran
> (`gen-glue-skipped`, `gen-glue-full`); model-checked: in `copying_allocate_slow`, from
> H-GEN-FRESH states, every placement in the last old page's tail sets it and no allocation
> clears it (`heap-quota-rust-gen-grow`, LP64, ILP32, ILP32-4k, ILP32-esp32, ILP32-abi; mutants
> `-refused-not-owed`, `-tables-not-owed`, `-limit-not-owed`, `-page-clears`, at the first
> four); reviewed: no other code clears it (its one assignment of false), the other allocation
> paths that set it or allocate with generations off, the persistence of H-GEN-FRESH until the
> next allocation, and `TwoSpaceHeap::collect`'s sequencing].
>
> After either result, the next minor collection's E6-E9 are established by this protocol, and
> E7 and the tiling at the next minor collection hold for the steps of T1's E7 [proved for runs
> of `gmut::vstep`: `gmut::theorem_minor_chain` after a minor collection,
> `gnext::theorem_chain_after_compaction`, `theorem_chain_after_sweep`,
> `theorem_chain_after_evacuation` after a full one, `gmut::theorem_minor_chain_aging`
> after a minor collection that kept its page young (the old pages alone tiled:
> `gage::theorem_old_tiled_aging`), `gpart::theorem_minor_chain_split` after a minor collection with
> the split rule (`m = tn - 1` pages promoted; the next old space tiled: `gpart::lemma_split_after`,
> `split_old_all`), in the next collection's numbering of objects by
> `gnext::theorem_next_derivation`; reviewed: that the VM's steps are such steps, and the
> embedding `gnext::embeds`].

## 10. Stage B2 (branches `gc/generational-stage-b2`, `gc/generational-b2-bridge`): status

- **T1/T2 texts**: done (section 9, in force since 2026-12-19).
- **B'' (the post-weak-processing state from the pre-collection state, the
  end-to-end theorem)**: **done** on branch `gc/generational-b2-bridge`
  (`src/gspec.rs`, bridge configuration, 13 items) **[proved]**, by the
  planned route, reusing `bridge::lemma_fin_rep_w` unchanged. Section 10.1.
- **Density clause and `otiled` from `collect_ip`**: done (section 11).
  The placement loop's invariant did not need to change: `places` already
  ensures that its map is the spec placement `pmap`, so density is a
  lemma about `pmap`.

### 10.1 The end-to-end theorem of a minor collection (`src/gspec.rs`) [proved]

```rust
pub proof fn theorem_minor_collection(ap: Program2, cb: Seq<u16>, s: State2, n0: int,
                                      c: Ctx, oc: OCtx, h: H, ol: Map<int, (int, int)>, rem: spec_fn(int) -> bool,
                                      st: St, rptr: *mut usize, rv: Seq<AVal>, g: Seq<AVal>, gk: Seq<(int, int)>,
                                      nodes: Seq<Node>, nm: Map<int, PointsTo<usize>>, ncb: int, nn: int,
                                      tused: *mut usize, tn: int, op: Map<(int, int), PointsTo<usize>>)
    requires
        // minor_collect's precondition (the heap, the invariant, the nodes).
        mheap_ok(c, h), rs_ok(h, rem), keys_ok(h, nodes, ncb), c.map_cid != c.list_cid,
        0 <= ncb <= nn, nodes.len() == nn,
        // minor_collect's postcondition (MINOR_DONE).
        minor_done(c, oc, h, ol, rem, st, rptr, rv, g, gk, nodes, nm, ncb, nn, tused, tn, op),
        // The core's state at the collection point.
        running_ok(ap, s), roots_core(s, rv), h.objs.len() == s.heap.len(),
        forall|i| 0 <= i < s.heap.len() ==> obj_struct(saved(s).heap[i], h.objs[i], cb),
        heap_model_ok(s.heap, h.addr, cb),
        0 <= n0 <= s.heap.len(),
        forall|i| 0 <= i < s.heap.len() ==> (s.heap[i].ro <==> i < n0),
        forall|i| 0 <= i < s.heap.len() && from(h, i) ==> i >= n0,          // lemma_spec_collection_core_ip_w: <==>
        ro_const of the program's roots and literals in s.heap,
        null2(ap) == Value::Obj(c.nullid@ as usize),
        weak_keys_maps(ap, saved(s), h, nodes, ncb), cids_ok(ap, c),
    ensures ({
        let lv = live_seq(h, st);  let ren = ren_of(lv);  let back = back_of(lv);
        let a2 = Seq::new(back.len(), |k| st.addr2[back[k]]);
        exists|s1: State2| zapped(ap, saved(s), s1)
            && (forall|i| 0 <= i < s.heap.len() && !from(h, i) ==> s1.heap[i] == saved(s).heap[i])
            && collection(ap, saved(s), renamed(s1, ren, back))
            && gc_steps(ap, saved(s), renamed(s1, ren, back))
            && heap_model_ok(renamed(s1, ren, back).heap, a2, cb)
            && enc_seq(a2, renamed(s1, ren, back).stack) == enc_seq(st.addr2, s.stack)
            && enc_seq(a2, renamed(s1, ren, back).globals) == enc_seq(st.addr2, s.globals)
    }),
```

The hypotheses are those of `bridge::lemma_spec_collection_core_ip_w`
(the whole-heap theorem from the core's state) with three changes:
`mheap_ok` for `heap_ok`, `from(h, i) ==> i >= n0` for `<==>` (from-space,
the young objects, lies inside the non-program heap), and `minor_collect`'s
pre- and postcondition (the remembered-set invariant for the remembered
set `minor_done` is stated with; `minor_collect` instantiates it with
`rem_bytes(ol, *cp)`) for `collect_ip`'s. The conclusion is the
whole-heap theorem's: weak processing is the spec's `zapped`, and
renumbering the live objects (every old object, garbage included, and the
promoted young ones; `live_seq(h, st)`) at the collector's addresses is a
spec `collection` and a `gc_steps` step, represented by the core's heap
model. `s1` is existential because the heaps of the weak-processing chain
are existential in `ip_done`; it is `fin_state_w(ap, c, saved(s),
shadow(c, h), hf)` for `ip_done`'s witness `hf`; old objects are
untouched.

**Lemmas** (all in `gspec.rs`):

| Lemma | Content |
|---|---|
| `sval`, `sobj`, `sheap`, `sstate` (spec) | the spec shadow state: young references (`yval`) in old objects' values replaced by `null2(ap)` |
| `lemma_shadow_words` | every word of `gen::shadow_obj` in range is its shadowed word (`sword`; outside the reference slots words are raw) |
| `lemma_struct_shadow` | `obj_struct(sobj(o), shadow_obj(a))` and `obj_model_ok(sobj(o))` from `obj_struct(o, a)`, `obj_ok(a)`, `obj_model_ok(o)`: `aval(sval(v)) == sword(aval(v))`; word indices bounded through `lemma_struct_words`' `obj_rep` |
| `lemma_sstate` | the shadow state is in the VM's layout for `shadow(c, h)` and `heap_model_ok` at `h.addr`; same `ro`; young objects unchanged |
| `lemma_sobj_old` | an old object of the shadow state holds no young value |
| `lemma_backing_unshadow` | a `backing_array` chain of the shadow state ending in a young array is one of the real state |
| `lemma_zapped_restore` | `zapped(sstate(s), fin_state_w(sstate(s), ..))` gives `zapped(s, fin_state_w(s, ..))` when weak processing left the old objects alone |
| `lemma_minor_weak` | `lemma_fin_rep_w` on the shadow state and the shadow chain, then the restore: `zapped`, `rep(s1.heap, unshadow(h, hf))`, `heap_model_ok`, `after_ok` |
| `lemma_minor_objs_at` | `gmin::lemma_minor_post` for given witnesses of `ip_done`: `minor_objs` for `unshadow(h, hf)` |
| `lemma_roots_minor_live` | `bridge::lemma_roots_core_live` from `minor_objs`' root and closure clauses |
| `lemma_minor_s1` | the facts on `s1` and `hm = unshadow(h, hf)` the minor bridge needs |
| `lemma_minor_final` | `gbridge::lemma_bridge_minor` + `gcbridge::lemma_collected` + the one-step chain (as in `lemma_spec_minor`, plus the `enc_seq` clauses) |
| `lemma_minor_exists` | the theorem from `gathered` and `ip_done` (chooses the chain) |

**Deviations from the plan** (the stage B2 version of this section, commit
a0ad87b41).
1. *The backing chain*: the plan argued that an old object on the chain
   holds the same field in both states. That needs a fact the hypotheses
   do not give: a field the shadow state nulled is read as the null object,
   which must not be a list or large-array instance. Instead
   `lemma_backing_unshadow` shows that every object on a chain ending in a
   young array is young in the shadow state (each holds a reference to the
   next, which is young, and old objects of the shadow state hold no young
   value), so the chain consists of objects both states share. No
   hypothesis about the null object is needed.
2. *`s1`*: no new function: the existing `bridge::fin_state_w` applied to
   the real state against the shadow (`fin_state_w(ap, c, saved(s),
   shadow(c, h), hf)`) is the restored state, because weak processing left
   the shadow's old objects unchanged (`gmin::lemma_weak_young`).
3. *`minor_post` is not used*: its witness heap `hm` is not tied to
   `ip_done`'s chain, so the theorem uses `minor_done`'s `gathered` and
   `ip_done` conjuncts and re-derives `minor_objs` for `unshadow(h, hf)`
   (`lemma_minor_objs_at`, the body of `lemma_minor_post`).
4. *`lemma_spec_minor` is not called*: `lemma_minor_final` composes
   `lemma_bridge_minor` and `gcbridge::lemma_collected` itself (it also
   needs the latter's `enc_seq` clauses), so `lemma_spec_minor` stays a
   top-level theorem and `THEOREMS.txt` gains exactly one entry.
5. The theorem is split into six provers (`lemma_minor_weak`,
   `lemma_minor_objs_at`, `lemma_minor_s1`, `lemma_minor_final`,
   `lemma_minor_exists`, the theorem) so that no function carries
   `minor_done`'s and `ip_done`'s unfolded contexts together with the
   spec's; the first version (one function) exceeded `--rlimit 5`.

**Checks (stage B'').** `verified/gc/check.sh`: all sections pass; Verus
602 verified, 0 errors at 64 and at 32 bits (589 + 13); `gspec` verifies
with `--rlimit 5` at both widths (no function above 50 % of its limit;
measured with `opentoit-sandbox-artifacts/gc-generational/rlimit.sh`, the
largest is `lemma_minor_exists` at 1.5 % of its limit, logs
`logs/rlimit-b2bridge-gspec*`); no
`assume`, `external_body` or trusted item added; escape hatches unchanged;
`verified/check.sh --only verus,audit` passes and `THEOREMS.txt` gains
`theorem_minor_collection`.

**What remains for a minor collection's end-to-end chain**: the
derivation point (T1, stage C) that establishes the theorem's hypotheses
from the C++ (the core-level ones as `entry::derive` does for the
whole-heap collection, plus E6-E9), the core change of section 3.3 (stage
D) for E7. (`otiled` for the kept pages is proved: section 11.)

## 11. Tiling of the kept pages (branch `gc/generational-density`) [proved]

After a collection the pages it keeps are walkable object by object
(objects and one-word fillers, no gaps), as the next minor collection's
card scan needs for the old pages (`gscan::otiled`, E6). Proved from
`collect_ip`'s postcondition; executable code unchanged.

**The statements added** (all strengthening; every new predicate is
opaque and revealed only in `tiling.rs`):

- `dest::dense`, the density of a placement, now in `places::places`'s
  postcondition (`dense(*c, h, *final(mk), pl@)`):

  ```
  forall|j: int| #[trigger] marked(mk, j) ==> doff(pl, j) == 0
      || exists|j2: int| #[trigger] marked(mk, j2) && dpg(pl, j2) == dpg(pl, j)
             && doff(pl, j2) + size(h, j2) == doff(pl, j)
  ```

  Each destination is the start of its page or the end of another
  destination on its page. The placement loop is untouched: `places`
  already ensures `pl@ == pmap(..)`, and `tiling::lemma_pmap_dense` proves
  density for the spec placement (the cursor before a line is past a page
  start only after a non-empty line that left it there, `lemma_pst_last`;
  the last object of a line ends where its block ends, `lemma_line_end`).
- `slide::tops_ends`, a new conjunct of `slide::tops_ok`: each non-zero top
  is the end of a destination on its page. With `tops_ok`'s existing "at
  or above every destination" the top of a page is exactly its last
  destination's end, so there is no page tail between the last object and
  the used words (the sentinel follows directly). The slide writes
  `tused[dp] = dof + sz` after each object: one lemma call per write
  (`lemma_tops_ends_write`), one after zeroing (`lemma_tops_ends_zero`) and
  one between pages (`lemma_tops_next`, which also took `slide` itself from
  75 % to 27 % of its resource limit).
- `tiling::kept_dense(h, st, tn)`, in `inplace::finish`'s and
  `inplace::collect_inplace`'s postconditions and in `icollect::ip_done`
  (for the heap `hf` after weak and finalizer processing): a non-empty
  kept page starts with a copy, each copy ends at its page's top
  (`St::tus`) or where another copy starts, every word below a top lies in
  a copy (extents before shrinking). `lemma_kept_dense` derives it from
  `dense`, `place_ok` and `tops_ok`.
- The fillers of shrunk stacks are named by `shrink::lemma_cimg_fillers`:
  the copy keeps the extent `lay(o).size`, its own layout ends `red(c, o)`
  words earlier (at least one word after its start), and those last words
  are `Raw(filler_word())`.

**The page walk**:

```
pub proof fn lemma_kept_otiled(c: Ctx, h: H, st: St, rptr: *mut usize, rv: Seq<AVal>, rvp: Seq<AVal>, tn: int,
                               oc: OCtx, h2: H, ol: Map<int, (int, int)>, op: Map<(int, int), PointsTo<usize>>)
    requires
        heap_ok(c, h), collected_objs(c, h, st, rptr, rv, rvp, tn), kept_dense(h, st, tn),
        oc.no == tn,
        forall|p: int| 0 <= p < tn ==> #[trigger] oend(oc, p) == st.tus[p],
        forall|j: int| #[trigger] ol.contains_key(j) <==> 0 <= j < h.objs.len() && copied(st, j),
        forall|j: int| #[trigger] ol.contains_key(j) ==> ol[j] == (cpg(st, j), coff(st, j))
            && size(h2, j) == lay(cimg(c, obj(h, j))).size,
        forall|p: int, o: int| 0 <= p < tn && 0 <= o < st.tus[p] ==> #[trigger] op[(p, o)] == st.tp[(p, o)],
    ensures otiled(c, oc, h2, ol, op),
```

The old space here is exactly the kept pages (old page `p` = kept page
`p`, used words the tops), the located objects the copies at their
places, each copy's size its shrunk image's (`h2`: what a heap read back
from the words has, since a shrunk copy's length word holds the shrunk
length), the words those of the kept pages. `tiling::lemma_ip_done_dense`
extracts from `ip_done` a heap `hf` with `heap_ok`, `ip_collected` and
`kept_dense`, so the walk applies to `collect_ip`'s result directly (and
to `minor_collect`'s: `minor_done` contains `ip_done` on the shadow).

**Resource use** (units of 3,000,000 per rlimit second, limit 10; Verus
`--output-json --time-expanded`; script
`opentoit-sandbox-artifacts/gc-generational/rlimit.sh`), before -> after:

| Function | 64-bit | 32-bit |
|---|---|---|
| `slide::slide` | 75.4 % -> 26.6 % | 45.9 % -> 24.6 % |
| `slide::slide_obj` | 15.3 % -> 15.4 % | 13.2 % -> 20.0 % |
| `places::*` | unchanged (max `lemma_inner_step` 21.5 %) | unchanged (max 25.0 %) |
| `dest::*`, `shrink::*`, `icollect::*`, `inplace::*` | unchanged (max `shrink_one` 7.0 %) | unchanged (max 6.0 %) |
| new (`tiling.rs`, `lemma_cimg_fillers`) | max `lemma_kept_otiled` 2.6 % | max 2.6 % |

Outside these modules no function moved by more than 0.5 points; the
crate's maximum is now 33.5 % (64-bit, `itrace::restore_ip`) and 35.9 %
(32-bit, `fin::fin_node`). Before the change `slide::slide` was the one
function above 50 % (64-bit).

Re-measured after merging `wip/collector-proofs` (one pinned vstd,
`verified/check.sh` section `rlimit-margin`), `wip/collector-proofs`
274e1a7b2 -> this branch:

| Function | 64-bit | 32-bit |
|---|---|---|
| `slide::slide` | 41.2 % -> 23.9 % | 20.6 % -> 37.4 % |
| `slide::slide_obj` | 15.0 % -> 13.0 % | 14.2 % -> 14.3 % |
| `places::*`, `dest::*`, `shrink::*`, `icollect::*`, `inplace::*`, `gmin::*`, `gspec::*` | unchanged (max `places::lemma_inner_step` 20.0 %) | unchanged (max `places::do_obj` 39.7 %) |
| `tiling::*` (new) | max `lemma_kept_otiled` 13.4 % | max 11.9 % |

At 274e1a7b2 `statement::collect` failed at 64 bits under the pinned
vstd (79.3 %), on `wip/collector-proofs` itself as here; the merge of
`proofs/robustness-2` (6716a0d27, `statement::lemma_collected_pages`)
fixes it, and `verified/check.sh` section `rlimit-margin` then passes. A first version with the density lemmas
inside `places.rs` verified too but moved the untouched `places::do_obj`
from 19.3 % to 30.3 % (the module shares one Z3 context): they live in
`tiling.rs`.

**The next minor collection's old space** [proved] (`tiling.rs`): the old
space after a minor collection is the previous old pages with the kept
young pages appended (T2).

- `lemma_otiled_frame`: tiling survives any change of words strictly
  inside located objects (headers and fillers are not such words), given
  the bounds (`obounds`: each object at least one word, inside its page,
  below the used words) and disjointness (`oapart`).
- `lemma_old_tiled_scatter` (via `lemma_otiled_scatter`): from `mheap_ok`,
  `old_ok`, `otiled` before, `gen::gathered` for a remembered set of
  located objects (`rem_bytes` is one) and `scatter`'s frame (every word
  that is no gathered slot unchanged), the old pages are tiled after the
  write-back; a gathered slot is a reference slot, so strictly inside its
  object.
- `lemma_otiled_append`: two tiled page sets, the second's pages numbered
  after the first's (`oc.no = oc1.no + oc2.no`, objects of the second
  shifted by `oc1.no`, their words those of the second set), are tiled
  together. `lemma_kept_otiled` now also ensures the `obounds` and
  `oapart` the append needs for the kept pages.

So the old space's tiling after a minor collection follows from its
tiling before, `scatter`'s frame and `collect_ip`'s statement. The chain
is closed in section 12 (`tiling::theorem_next_old_tiled`, with the frame
added to `minor_collect`'s postcondition).

**What stays derived** (E6 as amended in section 9): that nothing changed
a header or a filler word of an old page, or an object's size, between
collections (the mutator writes fields; the core contract change of
section 3.3 can make that a theorem for the verified core's stores), and
that the C++ hands over the old pages in the order of the protocol.

## 12. The chain closed, and robustness (branch `gc/generational-chain`) [proved]

**The write-back's frame** is now a conjunct of `gmin::minor_collect`'s
postcondition (on `MINOR_DONE`: every old-page word that is no gathered
slot is unchanged, `!gslot_in(ol, gk, key) ==> final(op)[key] ==
old(op)[key]`). `minor_done` itself is unchanged, so
`gspec::theorem_minor_collection` verifies as before.

**The theorem** (`tiling.rs`, in `THEOREMS.txt`):

```
pub proof fn theorem_next_old_tiled(c: Ctx, oc: OCtx, h: H, ol: Map<int, (int, int)>, rem: spec_fn(int) -> bool, st: St,
                                    rptr: *mut usize, rv: Seq<AVal>, g: Seq<AVal>, gk: Seq<(int, int)>, nodes: Seq<Node>,
                                    nm: Map<int, PointsTo<usize>>, ncb: int, nn: int, tused: *mut usize, tn: int,
                                    op0: Map<(int, int), PointsTo<usize>>, op: Map<(int, int), PointsTo<usize>>)
    requires
        mheap_ok(c, h), old_ok(c, oc, h, ol), otiled(c, oc, h, ol, op0),
        forall|j: int| rem(j) ==> #[trigger] ol.contains_key(j),
        0 <= ncb <= nn, nodes.len() == nn,
        minor_done(c, oc, h, ol, rem, st, rptr, rv, g, gk, nodes, nm, ncb, nn, tused, tn, op),
        forall|key: (int, int)| !gslot_in(ol, gk, key) ==> #[trigger] op[key] == op0[key],
    ensures exists|hf: H| hf.loc == h.loc && #[trigger] next_old_tiled(c, oc, h, ol, hf, st, tn, op),
```

`next_old_tiled` says: every old space `(oc2, h2, ol2, op2)` that
`next_old` describes is `otiled`. `next_old` lists the old pages first,
unchanged (the same used words, objects and places, with their words after
the write-back), then the kept young pages in table order (used words the
tops, each copy at `(oc.no + cpg, coff)` with its shrunk image's size,
words those of the kept pages). `hf` is the heap after weak processing,
the heap whose copies `ip_done` describes. `rem_bytes(ol, cp)`, the
remembered set `minor_collect` uses, satisfies the `rem` hypothesis. E6
(section 9) now derives only three things: (i) no header or filler word
of an old page changed, (ii) no object changed size in place, (iii) the
order in which the pages are handed over.

**Robustness** (script `opentoit-sandbox-artifacts/gc-generational/
bench.sh`: the module under crate names `lib`, `toit_gc`, `zzz`, Z3 seeds
0 (default) to 3, 64 and 32 bits, 24 runs; share of the limit):

| Function | before (`wip/collector-proofs` 5eb201896) | after |
|---|---|---|
| `slide::slide` | 20.6-104.5 %, 1 run failed (32-bit, `toit_gc`, seed 0) | 12.2-22.1 %, all pass |
| `statement::lemma_objs` | 6.7-15.3 %, 1 run failed (32-bit, `lib`, seed 3) | 0.6-0.7 % (parts: `_live` 0.6-0.7 %, `_apart` 2.8-6.4 %, `_copies` 1.7-2.0 %, `_join` 0.1 %), all pass |
| `statement::collect` | 23.0-54.9 %, all pass | 22.2-28.5 %, all pass |

- `slide::slide`: 53 % of its instantiations came from `fpages_ok`'s
  pairwise order of the page starts, which only its callees need. Now
  `hide(fpages_ok)` in `slide`'s body, with the two facts the proof itself
  uses given explicitly: `tiling::lemma_fs_room` (a page's start is
  aligned and has room above it) and the permission of a page's top.
- `statement::lemma_objs` calls four lemmas, each a query of its own:
  `lemma_objs_live` (copied iff reachable, addresses, references),
  `lemma_objs_apart` (distinct addresses), `lemma_objs_copies` (places,
  words, roots), `lemma_objs_join` (the clauses give `objs_pre`; asserted
  inline, that step failed under one seed).
- `statement::collect` has `#[verifier::spinoff_prover]`: with the three
  new lemmas in its module it failed one run (64-bit, `zzz`, seed 2: the
  module's earlier queries steer it); in a Z3 instance of its own it uses
  22.2-28.5 % in every run, the same under every crate name.

## 13. Stress fixes (branch `gc/stress-fixes`)

The whole crate (every module, the generational ones included) under
crate names `lib`, `toit_gc`, `zzz`, Z3 seeds 0-3 and both widths, 24
runs, 416 functions each (script `opentoit-sandbox-artifacts/
gc-generational/bench_crate.sh`; module runs for itrace and fin with
`bench.sh`). Share of the limit, worst and best run; before =
`wip/collector-proofs` dfc89dd1e:

| Function | before | after |
|---|---|---|
| `slide::slide_obj` | 12.3-29.5 %, 3 runs failed | 9.1-26.4 %, all pass |
| `weak::lemma_restore` | 5.4-11.6 %, 2 runs failed | all pass |
| `places::do_obj` | 10.3-66.3 % | 7.8-34.8 % |
| `fin::fin_node` | 16.7-63.8 % | 11.6-39.8 % |
| `itrace::restore_ip` | 18.8-42.0 % | at most 33.0 % (with `weak_ip`) |
| `itrace::weak_ip` | 18.1-41.0 % | at most 33.0 % (with `restore_ip`) |

After the change no function fails in any run. The widest left are
`places::lemma_inner_step` (17.5-41.1 %, untouched) and
`weak::trace`/`weak::weak_pass` (at most 32.4 %).

- `hide(fpages_ok)` in `slide_obj`, `places::do_obj`, `fin::fin_node`,
  `itrace::restore_ip` and `itrace::weak_ip`, as in `slide` (section 12):
  the page table's pairwise order is for their callees. The facts their
  own proofs used from it are given by `tiling::lemma_fs_room` (and, in
  `slide_obj`'s copy loop, as two invariant clauses).
- `weak::lemma_restore`: its heap part is a query of its own,
  `split::lemma_restore_heap` (new module `split.rs`).
- `fin::fin_node`: `#[verifier::spinoff_prover]` (with only the hide it
  used 49.6 % in the default run).

## 14. Stage D (branches `gc/generational-core-barrier`, `gc/generational-core-barrier-2`): the core's barrier contract

Section 3.3's delta, made, with the device code of the core unchanged.
Generations stay off everywhere: this stage only strengthens what the core
proves about the barrier it already executes for the C++ collector.

**What the core proves now** (`verified/core/src/view.rs`) **[proved]**:
1. *Ghost young boundary and running stack*: `HeapMem` (the heap model the
   derivation point creates) gains `young_base` (the young objects are
   the ids from it on; allocation appends) and `running` (the running
   task's stack object). Accessors `Heap::young_base()`, `Heap::running()`.
2. *`rs_inv` in the type invariant*: `Heap::inv` gains `young_base <=
   objs.len()` and the opaque `rs_held`: every object with an id below
   `young_base`, other than `running`, not read-only, that holds a
   reference to a young object (`view::young_ref`) has its card marked.
   The running stack is left out because the core writes its words
   (`StackMem`) without a barrier and its model contents are those of its
   last suspension. Public statement `view::rs_inv(h)`, available in exec
   contexts through `Heap::rs_inv_holds` (no code). Every verified
   mutator keeps the clause (lemmas `lemma_rs_update`, `_cards`, `_push`,
   `_content`, `_array`, `_store`) and ensures `young_base` and `running`
   unchanged.
3. *A store and its barrier as one mutation*: Verus checks `Heap`'s type
   invariant at the end of every call that mutably borrows a field of the
   heap view; with the remembered-set clause, the state between the word
   store and the card store does not satisfy it. The first version (branch
   `gc/generational-core-barrier`) therefore stored the card byte first;
   on the classic ESP32 that changed the register allocation of the whole
   run loop (2-4 % slower compute-bound benchmarks, 160 bytes less IRAM:
   `opentoit-sandbox-artifacts/core-barrier-device/README.md`). Now the
   card-byte permissions are part of the heap model (`HeapMem::cards`,
   formerly the field `Heap::cards`), so the word store and the card store
   are one mutation of it: `store_marked` (`set_field`, `set_element`, via
   `Heap::write_word_marked`) and `copy_marked` (`array_copy`) perform
   exactly the old operations in the old order (the word or the memmove,
   then the card byte computed from the bias read after the store) and
   the type invariant is checked once, after both. `lemma_heap_ok_cards`:
   the heap invariant does not depend on the card bytes. A pending-card
   ghost (the alternative) would put an exception into the invariant that
   every public boundary would have to rule out, i.e. a pre- and
   postcondition of every handler; with the window inside one function
   that returns with the invariant restored, no exception is needed.
4. *The card-byte link*: `Heap::lemma_card_byte`: `card_marked(obj)` holds
   exactly when `card_byte(card_index(obj).wrapping_add(bias()))` is
   `Some(NEW_SPACE_POINTERS)` (`card_byte(a)`: the byte whose permission,
   at address `a`, the heap holds), the form T1's E7 needs to state
   `rs_ok(h, rem_bytes(ol, cp))` from the core's invariant.
5. *`set_word`*: its trusted contract gains the store's ensures, the mark of
   `obj` and "marks only accumulate"; `view::lemma_set_word_rs` proves that
   those ensures keep `rs_inv`. In force since 2026-12-19 (trusted-text
   extension; old and new text in `verified/core/TRUSTED.md`; its requires
   tightened in section 17.4). The first version also appended a
   remembered-set sentence to the `Heap::new` derivation point; it is
   withdrawn from the trusted text (section 17.5: as Verus states it,
   nothing constrains `young_base` and `running` there, so the clause holds
   with `young_base == 0`, and T1 does not refer to them). `Heap::new` takes
   one `assume_new` fewer (the card permissions come with the heap model's).
6. *The running stack's card* (`verified/gc/src/grun.rs`, not linked):
   `mark_running` dirties the card byte of the running stack's header
   (old page `p`, offset `o`); `lemma_rs_running` turns "`rs_ok` but for
   the running stack" plus that mark into `rs_ok`, `minor_collect`'s
   precondition. The C++ convention of marking the running stack's card
   at 8 sites thus leaves the trusted base of a minor collection once
   stage C's entry calls it.

**Unchanged, as the design claimed**: no handler proof, no statement of
`gc_steps`, `heap_model_ok` or any other module of the core changed; only
`view.rs` was edited (plus `grun.rs` in the collector). There is one
configuration: the invariant is proved for the code that runs everywhere
(no feature).

**C++ side of the new `set_word` clause**: nothing new. `set_word` is
Rust (external_body), called only by the checked loop (plain Rust,
programs not accepted, not on devices); no VeriFast or ESBMC job covers
its body. Its card address is the verified barrier's expression; that this
is the C++ card of the object's header is
`verified/cxx/annotated/heap/remembered_card.render`
(`published_card_address`) with the layout check of `CARD_SIZE_LOG_2`.
The C++ primitives' stores remain stage E.

**Device code: identical** to `wip/collector-proofs` a5ff4326f
(normalized disassembly):
- the device staticlib (`verified/vmverify/staticlib`, device profile,
  features `device-runtime,checked-loop,sandbox-gc`) for
  `xtensa-esp32-none-elf` (toolchain `toit-esp`, 48,959 lines, .text
  120,845 bytes) and `thumbv7m-none-eabi` (39,924 lines, .text 107,174):
  `opentoit-sandbox-artifacts/gc-generational/cmpcode.sh`, "identical after
  normalization" for both;
- the core crate alone as devices build it (no default features, release,
  codegen-units=1, tail-dup-size=12) for `thumbv7m-none-eabi` (66,504
  bytes, 23,798 instructions) and `riscv32imac-unknown-none-elf` (65,376
  bytes, 23,312 instructions): identical with the symbol names replaced
  (the crate disambiguator differs by source path).
Host code is the integration branch's as well (same operations); the
first version's host gain (0.7-1.7 % fewer instructions) is not kept.
Scripts: `opentoit-sandbox-artifacts/gc-generational/stage-d/`.

**Checks (stage D, `gc/generational-core-barrier-2`).** `verified/check.sh
--only verus,verus32,verus-cargo,verus-gc,rlimit-margin,audit,audit-test,
contracts,epoch,epoch-self-test,spec-tests,no-python` passes: spec 1277,
core 1381, core-split 1383 verified at 64 bits; spec 1277, core 1383,
core-split 1385 at 32 bits; `cargo verus verify`: core 1381; the collector
640 at both widths (`grun` 4 of them). One configuration (no feature).
Every function within 50 % of its limit (the heap view's at most 2.6 %:
`copy_elements` at 32 bits); no `assume`, `external_body` or trusted item
added, one `assume_new` fewer (`Heap::new`, `verified/TRUSTED.toml`).
`THEOREMS.txt` gains `view::lemma_set_word_rs`, `Heap::lemma_card_byte`,
`grun::lemma_rs_running` (theorems), `Heap::rs_inv_holds`,
`grun::mark_running` (exec entry points). New verification epoch
`c0a4571b` (view.rs is an input). `verified/check.sh --tests --only
sandbox-ctests,sandbox-off` passes (186 sandbox ctests; the VM without
sandboxes).

## 15. Stage C (branch `gc/generational-stage-c`): the VM integration, host first

**Side branch.** T1 and T2 (section 9) are not approved; nothing here goes
to the main line until they are. The stage makes them concrete: the code
that would rest on them runs, is tested and measured. Durable notes:
`opentoit-sandbox-artifacts/gc-generational/stage-c.md` (logs, scripts,
tables).

### 15.1 What is wired

- **The Rust entry** (`entry.rs`): `derive_minor` (`external_body`, 27
  `assume_new`; its doc comment is T1 word for word plus the E4 amendment
  of 15.3), `entry_minor_ok` (T1 formally), the verified `collect_minor`
  and the C entry `toit_gc_collect_minor` (only with the crate feature
  `minor`, which the VM library's `sandbox-gc-gen` feature turns on).
  `collect_minor`: `gentry::check_octx` (run-time check of the old-space
  tables, `octx_ok`; 0 = `MINOR_BAD` if it fails), `grun::mark_running`
  (the running stack's card when it is on an old page) with
  `grun::lemma_rs_running`, `gmin::minor_collect`; returns `tn` (proved
  `1 <= tn <= nf` from `ip_pages`), `usize::MAX` (`MINOR_FULL`) or 0.
  Listed in `TRUSTED.md` section 11 (in force since 2026-12-19) and in
  `verified/TRUSTED.toml` (the audit passes with them; `check.sh`'s audit
  now sums the counts per file and kind).
- **The C++ glue** (`src/sandbox_gc.cc`, `SandboxRustCollector::
  collect_minor`, `TwoSpaceHeap::rust_gen_*`; CMake
  `TOIT_SANDBOX_RUST_GC_GEN`, hosts only, needs `TOIT_SANDBOX_RUST_GC`;
  selection `TOIT_SANDBOX_GC=rust-inplace-minor` (untrusted processes) or
  `rust-inplace-minor-all`; the prototype's `rust-inplace-gen` names are
  untouched): the first `rust_gen_old_count_` pages of the copying space's
  page list are old (`rust_gen_old_[i]`, used words `rust_gen_used_[i]`),
  the rest young. A minor collection builds the young tables (pages sorted
  by address, mark and line words, new tops), the old tables (`otab`,
  `oused`, `cdtab[p] = GcMetadata::remembered_set_for(otab[p])`), the root
  array (the `sandbox_gc_roots` roots, then room for `max(4096, old words /
  256)` gathered slots; knob `TOIT_SANDBOX_GC_GEN_ROOM`), the slot buffer,
  the nodes (15.3) and the running stack's place; after `MINOR_DONE` it
  writes the roots back, acts on the verdicts, writes the sentinels, clears
  the young pages' mark bits, relinks the kept young pages after the old
  ones in table order (they become old, used words their new tops), keeps
  the first freed young page as the fresh page and frees the rest, clears
  the card bytes of the heap's own pages (old pages with a dirty card, the
  promoted ones, the fresh one). `MINOR_FULL`/`MINOR_BAD`, or tables that
  can't grow: nothing written, a full collection (the proved collector over
  all pages) instead. After a full collection the kept pages are the old
  pages (cards cleared) and the spare page, if kept, the fresh one.
- **The fresh-page rule** (T2): with generations on, the young space starts
  page-aligned after every collection (the spare page, or the allocation
  window closed at the last old page's top so that the next allocation
  takes a fresh page in `copying_allocate_slow`, where the heap's limit and
  the floor apply). Two refinements found by the suites (15.4): below
  `TOIT_SANDBOX_GC_GEN_MIN_KB` (default 1024) generations are off and the
  page list after a full collection stays exactly as the proved collector
  leaves it (the next collection is a full one anyway: the old space only
  changes at a collection); where the fresh page is not taken with the
  window closed (`max_external_allocation()` below a page: the heap's
  limit, its quota or the sandbox floor; the proved collector's tables for
  it refused; or a refusal by the system heap or the page pool: the latter
  two since `gc/gen-consolidated-3` and `gc/consolidated-fixes`), the last
  old page's tail is reopened and the next collection is
  a full one (`rust_gen_full_next_`), as the proved collector without
  generations would allocate there. Both keep T2's point: no minor
  collection runs while an old page holds an object allocated after the
  last collection that ran (as first written, a skipped full collection
  lost the second refinement's flag: section 17.1).
- **Policy** (hosts, section 4): young pages `clamp(old / 8, 1 MB, 4 MB)`
  (knob `TOIT_SANDBOX_GC_YOUNG_KB`), a minor collection when they reach it
  and a page is to be added; a full one at the heap's limit (twice the heap
  after the last full collection: the old space doubled), after a minor
  that freed less than a quarter of the young space, after a refused page,
  on try-hard (the second attempt of the GC-and-retry protocol, `process-
  stats --gc`), and as the fallback.
- **Verify mode** (`TOIT_SANDBOX_GC_VERIFY=1`), extending the whole-heap
  collector's: before each minor collection the remembered-set invariant
  itself (every old object but the running stack holding a young reference
  in a reference slot has a dirty header card; a violation stops the VM
  naming the object, its class and the slot: the reproducer for stage E)
  and the old pages' tiling; after it the whole heap: every page holding
  objects walked object by object, every reference of the runtime (roots,
  finalizer nodes) and of every object on every page must be an object
  start below its page's top (a reference into a freed young page is
  reported as dangling), then a reachability walk from the roots over the
  whole heap checks the same for every object it reaches; freed space is
  poisoned.
- **Statistics**: `TOIT_GC_STATS=1` prints a `GCGEN2` line per heap
  (minors, fulls, fallbacks and buffer-full fallbacks, minor and full time
  and maxima, young and promoted bytes, old pages with a dirty card, peak
  pages, reopened tails, the minor's phases: glue before the call, the
  call, glue after it).

### 15.2 The trusted derivation as implemented

`entry::derive_minor`'s doc comment is section 9's T1 (it says first that it
is in force since 2026-12-19). Its formal postcondition `entry_minor_ok` is
`gmin::minor_collect`'s precondition with two parts left to the verified
`collect_minor` instead of the derivation, both as T1's text describes
them: `octx_ok`'s table properties (checked at run time; the derivation
claims only the tables' lengths, `gentry::octx_shape`) and the running
stack's card (E7 is derived as `grun::rs_ok_but` for the running stack `x`,
with `x`'s place `(run_p, run_o)` when it is on an old page and `run_p >=
no` when it is no old object; `mark_running` then dirties its card). The
E4 amendment of 15.3 is added in brackets. T2 is unchanged except for the
fresh-page rule's two refinements (15.1).

### 15.3 Contract mismatch found: the finalizer nodes of old keys [proved]

Section 4 said: "an old key is alive (`itrace::mlive`: `!from`), KEEP;
nodes are passed for all keys". The proved statement does not give that:
`fin::fate` grants KEEP (and QUEUE) only for an active key, and
`fin::key_active` is a from-space object, so in a minor collection a node
whose key is old can only get DELETE, its key and lambda words
unconstrained:

```rust
pub proof fn gfin::theorem_old_key_delete(.., q: int, j: int)
    requires minor_done(c, oc, h, ol, rem, st, rptr, rv, g, gk, nodes, nm, ncb, nn, tused, tn, op),
             0 <= q < nn, nodes.len() == nn,
             nodes[q].key == AVal::Ref(j), !from(h, j), nodes[q].kind != KIND_TOIT_QUEUED,
    ensures  nm[6 * q + 3].is_init() && nm[6 * q + 3].value() == DELETE,
```

The C++ acts on DELETE by unlinking and deleting the node (`sandbox_gc_
verdicts`). Found by the first targeted test: run as designed, the first
minor collection after a key became old dropped its registration for
good: a Toit finalizer never ran, an old weak map stopped being weak (its
entries were never zapped again), a VM finalizer's external memory would
never have been freed. In the whole-heap collection a key outside
from-space is a program-heap object and DELETE is right, so the fate is
not wrong; the minor collection must not hand such nodes over as they are.
**The fix** uses what the fate already states for queued Toit nodes:

```rust
pub proof fn gfin::theorem_queued_keep(.., q: int)
    requires minor_done(..), 0 <= q < nn, nodes.len() == nn, nodes[q].kind == KIND_TOIT_QUEUED,
    ensures  nm[6 * q + 3].value() == KEEP,
             nm[6 * q + 1].value() == enc(st.addr2, nodes[q].key),
             nm[6 * q + 2].value() == enc(st.addr2, nodes[q].lam),
             forall|j| nodes[q].key == AVal::Ref(j) && 0 <= j < h.objs.len() && !from(h, j)
                 ==> st.addr2[j] == h.addr[j],
```

So the glue (`ObjectHeap::rust_gen_fill_nodes`, `rust_gen_apply_verdicts`)
hands a callback node (registered or queued) whose key is on an old page
over with kind `KIND_TOIT_QUEUED` (the collector only sees the kind; the
C++ keeps the node in its own list and acts on KEEP: key unchanged, lambda
at its new address), and leaves out a VM node whose key is on an old page
(no lambda, the key does not move: nothing to update; its memory is freed
by the full collection that finds the key dead). E4's admissible kinds
(`<= KIND_WEAK_QUEUED` for the callback part) and `keys_ok` (which
constrains from-space keys only) already allow this; the amendment of T1's
E4 says which nodes get the kind and which are left out. The change is to
which nodes the C++ hands over: no proved statement changed; the two
theorems (new module `gfin.rs`, 3 items) state the mismatch and the fix's
guarantee from `minor_done`.

Other things the integration needed that the design did not spell out (no
proof involved): the running stack's place looked up among the old pages
(`run_p`, `run_o`), the young pages sorted by address for `check_ftab`
(insertion sort, as the whole-heap glue), the fresh-page rule's two
refinements (15.1), the old-page arrays grown before the call (a failed
growth is a fallback before anything is written), and the VM forbids the
throwing `operator new` (verify mode uses plain arrays, no STL).

### 15.4 Tests

- **Crate**: `verified/gc/check.sh`, all sections: Verus 651 verified, 0
  errors at 64 and at 32 bits (640 before: `gentry`, `entry`'s two new
  functions and `gfin` add 11); audit (the derivation listed); 32 tests per
  width; no-panic as before.
- **Targeted** (`tests/sandbox/rust-gc/minor-test.toit`, registered with
  `TOIT_SANDBOX_RUST_GC_GEN`, three ctests, verify mode, generations at
  any size, a one-page young space, a 2 MB old ballast): `paths`
  (instance fields, nested objects, array elements, `Array_.replace`,
  `List.replace`, list growth (a young backing store in an old list), a
  suspended task's old stack holding young objects across collections, an
  old weak map with kept and loose young values, finalizers on an old key
  (kept by a minor, run after a full collection), on young keys (run after
  a minor), on a young key held by an old object (kept)); `buffer`
  (`TOIT_SANDBOX_GC_GEN_ROOM=16`: 2000 remembered slots, `MINOR_FULL`, the
  full collection instead, nothing lost; then minors again); `stress` (200
  rounds of mutations of old objects with young values, a full collection
  every 17th round, about 190 minors, every value checked). All pass; the
  `paths` mode failed before the fix of 15.3.
- **Sandbox ctests in the new mode** (`TOIT_SANDBOX_GC=rust-inplace-minor-
  all`, verify mode, `build/host-gen`): default policy 192/192; with
  generations forced on at every size (`TOIT_SANDBOX_GC_GEN_MIN_KB=0`,
  `TOIT_SANDBOX_GC_YOUNG_KB=32`) 190/192: `net/http-read-all-test` (a
  sandbox whose heap is two pages at its quota runs out of memory: its
  `GCGEN2` line shows 38 full collections, no minor one, the last page's
  tail reopened 27 times: the one-page young space asks for a collection
  where the heap could still take a page, and at the quota every
  collection is a full one; with `TOIT_SANDBOX_GC_YOUNG_KB=256` it passes;
  no verify failure) and `cli/large-array-
  chain-snapshot` (timeout at 120 s in verify mode, a known slow test; 79 s
  with the default policy). Before the refinements of 15.1 the default
  policy failed 5 quota tests (`heap-floor`, `quota-heap-receive-inline`,
  `reply-to-full-sandbox`, `try-finally-resource`, `net/http-read-all`).
- **Verify mode found no missing barrier** in any of these runs (the
  remembered-set check before each minor collection never fired), nor a
  dangling reference after one.

### 15.5 Measurements (64-bit host, 32 kB pages, the trusted main process, `-all` selections)

The large-heap set of gc-tail-nursery section 6 (`progs/trusted-load.toit`:
**large MB ROUNDS**, MB live in small objects, 1 MB of garbage and 1/64 of
the live set replaced per round; **mixed MB ROUNDS**, a stable old
generation of small maps, request-like garbage, 1/1024 of the live set
replaced per round), at about 8, 32 and 128 MB live. Build
`build/host-gens` (`TOIT_SANDBOX_RUST_GC`, `_GEN`, `TOIT_SANDBOX_GC_
PROTOTYPES` for the `GCSTATS` line), `TOIT_GC_STATS=1`, 3 runs each, median
[min-max], pinned to CPU 20. **The machine was shared** (load average
22-29 on 32 CPUs): spreads up to 2x; a second series of the minor mode
(`logs/m-parts.txt`) gave 669 ms instead of 1279 ms of GC at large 128 and
576 ms instead of 849 ms at mixed 128. Generational = the C++ collector
(its collections: scavenges + full); whole-heap = the proved collector
alone (`rust-inplace-all`); minor = this stage (`rust-inplace-minor-all`,
default policy). Scripts `stage-c/scripts/measure.sh`, `summarize.awk`;
log `stage-c/logs/m-large.txt`.

| workload | selection | collections (minor+full) | GC ms | longest pause ms | mean minor us | longest minor ms | longest full ms | peak pages | time ms |
|---|---|---|---:|---:|---:|---:|---:|---:|---:|
| large 8, 30 | generational | 4014+8 | 47.9 [46.6-49.7] | 3.97 | (12) | - | - | 273 | 329 [322-342] |
| | whole-heap | 0+90 | 874 [838-898] | 20.8 | - | - | 20.8 | 265 | 1187 [1147-1228] |
| | minor | 112+19 | 104 [102-121] | 14.6 [14.4-23.8] | 522 | 1.23 | 14.6 | 424 | 432 [413-521] |
| large 32, 30 | generational | 6535+10 | 210 [206-282] | 36.0 [29.6-45.7] | (32) | - | - | 1065 | 695 [643-925] |
| | whole-heap | 0+54 | 1819 [1674-1940] | 116 [84-116] | - | - | 116 | 1057 | 2372 [2174-2541] |
| | minor | 62+18 | 281 [244-370] | 74.1 [59.3-98.7] | 2233 | 4.66 | 74.0 | 1365 | 904 [807-1045] |
| large 128, 20 | generational | 14139+12 | 986 [949-1264] | 168 [119-206] | (70) | - | - | 4097 | 1916 [1893-2566] |
| | whole-heap | 0+48 | 4266 [3828-4742] | 474 [438-503] | - | - | 474 | 4228 | 5549 [5056-6174] |
| | minor | 93+18 | 1279 [777-1336] (2nd series 669) | 374 [198-375] (179) | 5624 (3419) | 10.9 (9.2) | 374 (179) | 4528 | 2750 [1931-3049] (1679) |
| mixed 8, 40 | generational | 5885+19 | 245 [231-277] | 10.8 | (42) | - | - | 321 | 864 [794-949] |
| | whole-heap | 0+114 | 941 [763-1214] | 18.2 [8.9-18.4] | - | - | 18.2 | 196 | 1541 [1272-1925] |
| | minor | 118+17 | 95.9 [92.5-166] | 12.2 [9.8-20.1] | 495 | 1.12 | 12.2 | 314 | 626 [617-1069] |
| mixed 32, 40 | generational | 7085+12 | 297 [286-333] | 24.4 [21.5-43.7] | (42) | - | - | 1249 | 920 [893-1014] |
| | whole-heap | 0+54 | 1348 [1329-1354] | 60.5 [54.4-68.8] | - | - | 60.5 | 777 | 2015 [1984-2023] |
| | minor | 66+17 | 177 [175-181] | 45.4 [45.1-45.8] | 1195 | 2.69 | 45.4 | 794 | 845 [838-853] |
| mixed 128, 40 | generational | 11892+12 | 814 [793-938] | 89.6 [86.5-137] | (68) | - | - | 4049 | 2067 [2014-2279] |
| | whole-heap | 0+44 | 2957 [2891-4372] | 353 [348-412] | - | - | 353 | 3097 | 4258 [4213-6215] |
| | minor | 72+18 | 849 [631-951] (576) | 323 [220-365] (201) | 3585 (2600) | 11.4 (5.6) | 323 (201) | 2705 | 2343 [1922-2692] (1750) |

(Generational "mean minor" in parentheses: its GC time over its collections,
almost all scavenges of a one-page new space.)

**Against the proved whole-heap collector**: total GC time 3.3-9.8x lower
(8 MB: 104 against 874 ms; 32 MB: 281 against 1819; 128 MB: 669-1279
against 4266; mixed: 96 against 941, 177 against 1348, 576-849 against
2957); workload time 1.8-3.3x shorter; longest pause somewhat lower
(it is a full collection in both, of a heap the minors keep smaller in
garbage); peak heap higher on the large workloads (+60 % at 8 MB, +29 % at
32 MB, +7 % at 128 MB: the young space, promoted garbage, page tails) and
about equal to higher on mixed (+60 % at 8 MB, +2 %, -13 % at 128 MB).

**Against the C++ generational collector**, honestly:
- *Total GC time*: worse on the large workloads (2.2x at 8 MB, 1.3x at
  32 MB, 0.7-1.3x at 128 MB), better on mixed (0.4x at 8 MB, 0.6x at
  32 MB, 0.7-1.0x at 128 MB).
- *Longest pause*: **worse everywhere**: it is the proved collector's full
  collection, 1.1-3.7x the C++ collector's full collection (14.6 against
  4.0 ms at 8 MB, 74 against 36 at 32 MB, 179-374 against 168 at 128 MB;
  mixed 12 against 11, 45 against 24, 201-323 against 90). The minor
  collections do not help the longest pause; only fewer or incremental
  full collections would.
- *Minor pauses*: mean 0.5 ms (8 MB, 1 MB young) to 2.2-5.6 ms (32-128 MB,
  4 MB young), longest 1.1-11 ms; the C++ collector's scavenges are 12-70 us
  but there are 50-150 times as many. With a fixed 1 MB young space
  (`TOIT_SANDBOX_GC_YOUNG_KB=1024`, `logs/m-parts.txt`): mean 1.0-1.3 ms,
  longest 2.1-3.9 ms, total GC 6-15 % higher than with 4 MB. The design's
  estimate (0.3-1.3 ms minors) holds for 1 MB young spaces; with 4 MB the
  survivors of the building phase (22-45 % of the young bytes promoted)
  make the slide dominate.
- *Where a minor's time goes* (`max_parts_us`, `call_us` of `GCGEN2`): the
  Rust call 85-90 %, the glue before it 3-6 % (tables, roots, nodes), after
  it 10-15 % (verdicts, relinking, card clearing).
- *Peak heap*: higher on large (+55 % at 8 MB, +28 % at 32 MB, +11 % at
  128 MB), lower on mixed 32 and 128 (-36 %, -33 %).
- *Workload time*: worse on large (1.3x at 8 and 32 MB, 0.9-1.4x at 128 MB),
  better on mixed (0.7x at 8 MB, 0.9x at 32 MB, 0.85-1.1x at 128 MB).
- *Full collections*: 17-19 per run, as many as the C++ collector's (8-19);
  most come from the "freed under 25 %" rule while the live set is built.

### 15.6 What the model-checked C++ glue jobs must cover (not written)

ESBMC jobs in the style of the heap-accounting ones (`verified/cxx/
harness/`), over renderings of `SandboxRustCollector::collect_minor`,
`TwoSpaceHeap::rust_gen_*` and `ObjectHeap::rust_gen_{fill_nodes,
apply_verdicts}`, with the Rust call and GcMetadata stubbed by their
contracts. Properties, by the obligation they discharge:

1. **Page-list surgery after a minor (T2)**: the page list afterwards is
   `old[0..no)` followed by `young[0..tn)` in table order and, if `tn < nf`,
   the spare page; every young page from `tn + 1` on is freed exactly once;
   no page is both kept and freed; `rust_gen_old_[no + i] = young[i]`,
   `rust_gen_used_[no + i] = tused[i]`, `rust_gen_old_count_ = no + tn`,
   `rust_gen_old_bytes_` grows by the kept bytes; the heap's page count
   never grows (`no + tn + spare <= no + nf`), so the quota invariant `O +
   N + E <= max(M, 2 pages)` is unchanged (promotion moves no byte).
2. **Table construction (T1 E1, E3, E6, E8)**: `ftab` is the list's pages
   after the first `no`, sorted (the insertion sort), each `TOIT_PAGE_SIZE`
   bytes; `mtab`/`ltab` the GcMetadata words of the same pages; `otab[p] ==
   rust_gen_old_[p]->start()`, `oused[p] == rust_gen_used_[p]`, `cdtab[p]
   == remembered_set_for(otab[p])`; `osorted` a sorted permutation of
   `otab`; the root array's first `nroots` words the root values and its
   capacity `rcap = nroots + room`, the slot buffer `room` words, all inside
   the reserved tables and disjoint.
3. **The node array (T1 E4 amended, T2)**: `rust_gen_fill_nodes` and
   `rust_gen_apply_verdicts` consume the same nodes in the same order
   (`is_old` gives the same answer for a key in both calls: the old pages
   are the ones before the collection, a left-out node's key is unchanged);
   a callback node with an old key has kind 2; the count equals the nodes
   written; apply acts on exactly `nn` verdicts.
4. **The running stack (T1 E7)**: `run_p < no` implies `otab[run_p] <=
   addr < otab[run_p] + oused[run_p] * W` and `run_o == (addr -
   otab[run_p]) / W`; `run_p == no` implies the stack is on no old page.
5. **Card clearing (T2)**: the bytes written are exactly
   `[remembered_set_for(start), remembered_set_for(end))` of the heap's own
   chunks (old pages with a dirty card, promoted pages, the fresh one): no
   other heap's card byte (the exclusivity argument of TRUSTED.md section 8
   extended to the remembered set).
6. **Fallback (T2)**: a failed `rust_gen_reserve`/`rust_gen_old_reserve`,
   or a Rust result of 0 or `RUST_MINOR_FULL`, returns `MINOR_FALLBACK`
   with no root slot, node, page list or heap word written; the caller then
   runs the full collection.
7. **The fresh-page rule (T2 with the refinements of 15.1)**: after every
   collection with generations on, either the allocation top is the spare
   page's start and that page is the list's last, or `top == limit` at the
   last old page's top; the only allocation into an old page is the
   tail reopening at the limit, which sets `rust_gen_full_next_`, and
   `collect` runs no minor collection while it is set.

### 15.7 Device builds

The option is not offered for devices (no Kconfig; `verified/CMakeLists.
txt` defines it only when not embedded); every C++ change is under
`TOIT_SANDBOX_RUST_GC_GEN`, the Rust C entry under the crate feature
`minor`. The classic ESP32 firmware at the base (79ce09fb0) and at the
head, without and with Kconfig TOIT_SANDBOX_RUST_GC (format 2 on the
core, sandboxes on, the IRAM settings of gc-rust-floor's fw-all.sh):
see 15.9.

### 15.8 What remains

- Done 2026-12-19 (in force by independent review): T1 (with the E4
  amendment of 15.3) and T2 (with the fresh-page refinements of 15.1); T2
  is an `[[assumption]]` in `verified/CONTRACTS.toml`, the derivation in
  `TRUSTED.md` section 11.
- Stage E (the C++ primitives' card clauses; verify mode found no missing
  barrier in the suites, which is evidence, not proof).
- The model-checked glue jobs of 15.6.
- Policy (stage F): the longest pause is the full collection (1.1-3.7x the
  C++ collector's); the "freed under 25 %" rule causes most of the 17-19
  full collections while a live set is built; a 1 MB young space halves
  the minor pauses for 6-15 % more GC time; aging (keep the last kept page
  young) would cut premature promotion. A 32-bit host and a SPIRAM board
  are unmeasured.
- The prototypes (`TOIT_SANDBOX_GC_PROTOTYPES`, the tail nursery) were not
  in the way and are untouched.

### 15.9 Checks (stage C)

- `verified/check.sh --only verus,verus32,verus-cargo,verus-gc,rlimit-
  margin,audit,audit-test,contracts,epoch,epoch-self-test,no-python`:
  passes (spec 1277, core 1381, core-split 1383 at 64 bits; spec 1277,
  core 1383, core-split 1385 at 32 bits; `cargo verus verify` core 1381;
  the collector 651 at both widths); no function above 50 % of its limit
  (2819 functions); no rlimit raised; the epoch unchanged (no input
  changed: `src/heap.h` and `two_space_heap.h` are reviewed headers, not
  inputs); `THEOREMS.txt` gains `gfin::theorem_old_key_delete`,
  `theorem_queued_keep` and the entry point `entry::collect_minor`
  (`grun::lemma_rs_running`, `mark_running` and `gmin::minor_collect` are
  now called by it).
- `verified/gc/check.sh`, all sections: passes (651 verified per width,
  audit, 32 tests per width, no-panic).
- Option off: `verified/check.sh --tests --only sandbox-ctests,sandbox-off`
  on the default build passes (186 sandbox ctests; the VM without
  sandboxes); the existing `rust-gc-all` section on `build/host-rgc`
  (`TOIT_SANDBOX_RUST_GC` without `_GEN`, `rust-inplace-all`, verify mode)
  passes, 1296/1296.
- The new mode: the full host ctest once, `RUST_GC_ALL_MODE=rust-inplace-
  minor-all verified/check.sh --only rust-gc-all --build build/host-gen`
  (verify mode, default policy, 1299 tests with the three new ones):
  1298/1299; `tests/sandbox/cli/large-array-chain-snapshot` timed out at
  its 120 s in verify mode (the minor collection's whole-heap check runs
  after every minor: 80 s alone with verify, 2.8 s without; the whole-heap
  collector 5.9 s, the C++ collector 1.4 s).
- Device builds unchanged: the classic ESP32 firmware (format 2 on the
  core, sandboxes on, gc-rust-floor's IRAM settings) built from the
  tracked files of 79ce09fb0 (base) and of 5eabe3b31 (head) and compared
  with `cmp-loaded.sh` (scripts `stage-c/scripts/fw-pair.sh`, log
  `stage-c/logs/chain-fw.log`): without the proved collector 16 loaded
  sections identical, `.flash.appdesc` differs only in the git-describe
  string (`v2.0.0-1254-g5eabe3b31` against `...-dirty`: the worktree had an
  uncommitted document when the second build ran; both are the worktree's
  describe, not the built revision); with Kconfig TOIT_SANDBOX_RUST_GC all
  17 loaded sections identical (`toit.bin` 1,463,600 and 1,474,800 bytes,
  as at the base).

## 16. Stage F (branch `gc/generational-stage-c2`): policy with data, and the glue's model-checker jobs

Side branch from `gc/generational-stage-c` (ea76a4592); T1 and T2 stayed
PROPOSED then (in force since 2026-12-19). Durable notes: `opentoit-sandbox-artifacts/gc-generational/
stage-c.md` (section "Stage F"), logs and scripts under `stage-c/`.

### 16.1 Policy

**The C++ collector's policy** (`two_space_heap.cc`): a scavenge of the
one-page new space promotes survivors of their second scavenge into the
old space; the old space is collected (`collect_old_space`, mark-sweep,
compacting when fragmented) only when a promotion fails, i.e. when the
old space cannot grow within the heap's limit (`OldSpace::
needs_garbage_collection`: `promotion_failed_`; the limit is twice the
heap after the last old-space collection, `ObjectHeap::
update_pending_limit`), or when the caller tries hard. There is no rule on
how much a scavenge freed. **The difference** (stage C): the minor policy
had one more trigger, a full collection after a minor that freed less
than 25 % of the young space, and its full collections also run while
generations are off (old space under `TOIT_SANDBOX_GC_GEN_MIN_KB`, 1 MB),
where every collection is a full one.

**Change**: the freed-share rule is now a knob, `TOIT_SANDBOX_GC_GEN_FREED_PCT`,
default 0 (off): full collections only at the heap's limit, on try-hard,
after a refused page, or as the fallback, as the C++ collector's. `GCGEN2`
now counts the full collections by reason (`full_why`: generations off,
limit, freed share, try-hard, page refused or old tail reopened, fallback),
their live bytes, and a lower bound of the old bytes dead at them (the old
space before less everything live after). The policy change touches no
part of T2 (the proposed text names no trigger).

**Measurements** (`stage-c/logs/f-large.txt`, `f-trace.txt`; table
`f-table.md`): the six workloads, 5 runs each (the C++ collector 7: 5 plus
2 traced runs for its old-space pauses), median [min-max], pinned to the
CPU that sampled most idle (CPU 15, 80-90 % idle while sampled; the machine
stayed loaded, load average 25-34). "minor before" = stage C
(`TOIT_SANDBOX_GC_GEN_FREED_PCT=25`), "minor after" = this stage, "minor
after, 1 MB" = with `TOIT_SANDBOX_GC_YOUNG_KB=1024`.

| workload | selection | full collections (why) | GC ms | longest pause ms | mean minor us | peak pages |
|---|---|---|---:|---:|---:|---:|
| large 8 | C++ generational | 8 (9 traced) | 66.6 [61.6-90.4] | 6.27 [5.64-7.40] | (16) | 273 |
| | whole-heap | 90 | 1269 [1186-1327] | 19.7 [19.0-20.7] | - | 265 |
| | minor before | 19 (15 off, 4 limit) | 142 [131-156] | 21.3 [18.7-22.9] | 640 | 424 |
| | minor after | 19 (15 off, 4 limit) | 139 [129-151] | 20.2 [19.9-23.6] | 637 | 424 |
| | minor after, 1 MB | 19 | 147 [134-152] | 22.3 [19.6-22.7] | 660 | 424 |
| large 32 | C++ generational | 10 | 269 [171-361] | 45.9 [26.7-55.3] | (41) | 1065 |
| | whole-heap | 54 | 2302 [1361-2446] | 107 [57.9-109] | - | 1057 |
| | minor before | 18 (13 off, 5 limit) | 318 [229-347] | 88.3 [55.6-94.9] | 2421 | 1365 |
| | minor after | 18 (13 off, 5 limit) | 318 [250-350] | 85.4 [60.4-96.2] | 2506 | 1365 |
| | minor after, 1 MB | 18 | 339 [232-353] | 84.3 [52.1-87.3] | 1072 | 1367 |
| large 128 | C++ generational | 12 | 1193 [1020-1358] | 178 [158-229] | (84) | 4097 |
| | whole-heap | 48 | 5111 [4734-6361] | 520 [444-626] | - | 4228 |
| | minor before | 18 (11 off, 6 limit, 1 freed) | 1228 [1089-1491] | 314 [289-385] | 6168 | 4528 |
| | minor after | 18 (11 off, 7 limit) | 1390 [1141-1714] | 417 [344-515] | 6115 | 4519 |
| | minor after, 1 MB | 18 | 1527 [1191-1790] | 429 [381-473] | 2291 | 4523 |
| mixed 8 | C++ generational | 19 (20 traced) | 391 [329-458] | 15.0 [12.5-17.2] | (66) | 321 |
| | whole-heap | 114 | 1684 [1545-1827] | 30.2 [23.1-38.2] | - | 196 |
| | minor before | 17 (13 off, 4 limit) | 182 [171-227] | 22.2 [18.7-43.4] | 920 | 314 |
| | minor after | 17 (13 off, 4 limit) | 177 [166-196] | 21.4 [17.9-22.7] | 868 | 314 |
| | minor after, 1 MB | 17 | 182 [147-190] | 21.2 [18.4-23.1] | 865 | 314 |
| mixed 32 | C++ generational | 12 | 505 [378-601] | 45.5 [28.4-57.0] | (71) | 1249 |
| | whole-heap | 54 | 2572 [2439-3142] | 99.2 [91.4-129] | - | 777 |
| | minor before | 17 (12 off, 5 limit) | 341 [311-393] | 95.3 [86.2-109] | 2034 | 794 |
| | minor after | 17 (12 off, 5 limit) | 353 [303-381] | 94.0 [80.9-122] | 2080 | 794 |
| | minor after, 1 MB | 17 | 372 [333-428] | 87.3 [84.9-110] | 1199 | 800 |
| mixed 128 | C++ generational | 12 | 1102 [923-1351] | 152 [95.1-238] | (93) | 4049 |
| | whole-heap | 44 | 4567 [3459-5312] | 411 [374-441] | - | 3097 |
| | minor before | 18 (11 off, 6 limit, 1 freed) | 1055 [910-1331] | 372 [318-443] | 4621 | 2705 |
| | minor after | 17 (11 off, 6 limit) | 730 [559-830] | 220 [124-243] | 4393 | 2755 |
| | minor after, 1 MB | 17 | 855 [689-997] | 229 [149-267] | 1765 | 2850 |

(The C++ collector's "mean minor" is its GC time over its collections, almost
all scavenges.)

**What the data says**:
1. **The freed-share rule was not the cause of the full collections**
   (stage C's guess, and this stage's premise): it fired at most once per
   run (large 128, mixed 128). Of the 17-19 full collections, 11-15 run
   while generations are off: the live set is under 1 MB at the start
   (the heap doubles from a page; every collection is a full one, of a
   small heap, a few ms at most); 4-7 are at the limit (the old space
   doubled), about the C++ collector's 8-19 old-space collections. Turning
   the rule off changes nothing measurable but the one run where it fired
   (mixed 128: 730 against 1055 ms of GC, longest pause 220 against 372 ms;
   large 128 went the other way, 417 against 314 ms, within the spread
   between runs).
2. **The longest pause is the full collection at the largest live set, and
   it is bounded by the full collection's speed, not by the count**: the
   proved collector takes 2.6-4.6 ms per MB live (full time over live bytes
   after, summed over the full collections of a run), the C++ old-space
   collection 0.9-1.9 ms per MB (traced runs: 0.94 at large 8, 1.52 at 32,
   1.35 at 128; 1.88, 1.32, 1.33 on mixed). At the largest full collection:
   C++ 194 ms at 106 MB live (large 128) and 117 ms at 77 MB (mixed 128);
   the proved one 314-417 ms at 78-97 MB and 220 ms at 50 MB.
3. **Premature promotion does not inflate the old space measurably on large
   heaps**: the old bytes dead at full collections are at least 0 MB at
   large 32 and 128 and mixed 128 (the bound is a lower one), 2.9-4.0 MB at
   the 8 MB workloads, 1.9-3.3 MB at mixed 32; promoted bytes are 8-134 MB
   per run. The data gives no case for aging (a survivor step); the bound
   is weak (it counts young survivors as old-live), so an exact measurement
   (marking the old pages' live bytes before a full collection) would be
   needed to rule it out.
4. **Young size**: 1 MB fixed against old/8 (1-4 MB): the mean minor pause
   halves to a third (1.1-2.3 ms against 2.1-6.1 ms at 32-128 MB), the
   longest minor 1.8-3.7 ms against 5.2-11.7 ms; total GC time 5-17 %
   higher; the longest pause (a full collection) unchanged. The default
   stays old/8 (lowest total); 1 MB is the choice when minor pauses matter.

**Against the C++ collector, after the change**: total GC time 0.45-2.1x
(better on mixed: 0.45x, 0.70x, 0.66x; worse on large: 2.1x, 1.2x, 1.2x);
longest pause 1.4-3.2x (the full collection); peak heap +55 % / +28 %
/ +10 % on large, -2 % / -36 % / -32 % on mixed.

**What bounds the full collection, and where its time goes** (Valgrind
callgrind, instructions, the proved collector alone on large 8 for 6
rounds: `stage-c/callgrind/`): of the collector's instructions, marking
35 % (`itrace::trace_ip`: `mark::empty_stack` and, with the 64-entry mark
stack, `mark::rescan` after its overflows), the slide 27 %, updating the
references 22 %, placement 15 %, weak and finalizer processing under 0.1 %.
**The 64-entry mark stack is not the bottleneck**: a measurement build with
4096 entries (`build/verified-mstack`, not committed) removes the rescans,
but their instructions move to `empty_stack` (1.07 G against 1.06 + 0.15 G)
and the run's total drops 3 %; the timed series (`f-mstack.txt`) shows no
gain within the noise. The structural reason for 2-4x the C++ collector's
time per MB: the C++ old-space collection is a mark-sweep (a mark, then a
sweep that builds free lists; it compacts only when fragmented), the proved
one a sliding compaction every time: a mark plus three passes over the live
objects (placement, reference update, slide). A faster full collection
would need (a) not compacting every time (sweeping to free lists, or
compacting only fragmented pages: a new proved allocator and placement
statement), (b) fewer passes (fusing placement and update, as Jonkers'
threading does; the C++ in-place prototype has that variant), or (c)
incremental or concurrent marking for the pause itself; none is a policy
knob.

### 16.2 The glue's model-checker jobs (section 15.6)

ESBMC jobs over the VM's code (`verified/cxx/harness/gen_glue.cc`,
`gen_nodes.cc`; families and mutants in their own area file
`verified/cxx/annotated/mc-mutants/gen.sh`, slow-tier entries in their own
block of `model-check-jobs.sh`, for a clean merge), LP64 and ILP32 (the
option is hosts only). The glue's steps became functions of their own
(`rust_gen_young_table`, `rust_gen_old_tables` with a heapsort instead of
`qsort`, `rust_gen_find_running`, `rust_gen_relink`; the node functions
`rust_gen_*_of` take the heap's three lists), the same operations;
`gen_glue_inc` extracts them from `src/sandbox_gc.cc` as `heap_quota_inc`
does for the whole-heap glue. One family per obligation of 15.6, each
property group with a mutant (a minimal defect of `src/` that must
violate exactly that property):

| 15.6 | family (CXXV_GEN_JOB) | properties (group) | mutants | CPU, LP64 (dev run) |
|---|---|---|---|---:|
| 1 | gen-glue-relink (1) | list = old pages, then kept young in table order; records; fresh page; each freed once; no growth (relink, freed) | new top not recorded; second freed page kept as fresh | 14 s |
| 2 | gen-glue-young-table (2), gen-glue-old-tables (8) | young table = the list's young pages, sorted; old tables in order with used words and card bytes; sorted copy sorted, a permutation (young_table, old_tables) | every page at slot 0; sorted copy of the first start only | 14 s, 95 s |
| 3 | gen-glue-nodes (3, slow tier) | count; array in list order, old key's callback node with the queued kind, old key's VM node left out (nodes) | stage C's finding put back (the old key's own kind) | 191 s |
| 4 | gen-glue-running (4) | place and offset; none only when on no old page (running) | used words counted inclusive | 3 s |
| 5 | gen-glue-cards (5) | only the page's own card bytes; all cleared; dirty reported (cards) | one byte past the page | 35 s |
| 6 | gen-glue-reserve (6), gen-glue-old-reserve (9) | a failed growth leaves tables and records as they were, frees nothing; a successful one keeps the records (fallback, records) | tables freed before the new ones exist; every slot gets the first record | 5 s, 60 s |
| 7 | gen-glue-fresh (7) | fresh page last, window over it, closed bytes; or window closed at the last old page's top (fresh) | window left open over the old tail | 47 s |
| 6, 7 | gen-glue-skipped (10; section 17.1) | a skipped full collection changes no generational state (old pages and used words, page list, window, pages taken since the last collection): a full collection owed stays owed and `rust_gen_minor_allowed` refuses; a full collection that ran pays it (its result reduced to the heap's first page) (skipped, ran) | the owed collection forgotten before the skip is known (the review's finding 1 put back); a minor allowed whatever is owed; the pages since reset; the owed collection not paid by one that ran | 16 s |
| 1, 7 | gen-glue-full (11; section 17.7) | after a full collection that ran and kept one or two pages: the owed collection paid; the kept pages the old ones in table order with their new tops; every kept page's cards cleared and no other page's; with generations on no tail reopened and the young space the spare page or the window closed at the last old top; with generations off window and tail as the collector left them; without room for the records generations off (full; the card clearing by job 5's contract) | new top not recorded; kept page's cards not cleared; tail kept; fresh-page rule with generations off; stale records kept | 47 s |
| 3 | gen-glue-is-old (12; section 17.7) | `rust_gen_is_old` over sorted starts answers exactly "on an old page" (is_old) | the byte after an old page counted | 5 s |

**Acting on the verdicts** (branch `gc/verdict-apply`): the out-of-bounds
dereference ESBMC reported in `rust_gen_apply_verdicts_of`'s VM-list lambda
was the model checker's, not the code's. ESBMC 8.6 gives the instantiations
of a template for two lambdas declared in the same function one symbol
(clang's USR of a closure type is "anonymous class in function f", without
a discriminator), so the second `remove_wherever` call ran the first one's
body with the other closure: with the callback lists' pass over an empty
list in the same function the VM pass fails, alone it passes; a 19-line
reproducer without Toit code fails the same way
(`opentoit-sandbox-artifacts/gc-generational/verdict-apply/lam.cc`,
`verdict-apply.md`). The whole-heap `rust_gc_apply_verdicts` had the same
shape (a wrong model too: its queue pass ran the registered list's body),
which probably explains the earlier out-of-memory of its glue job. Each
list's pass is now a function of its own with one lambda (the same
operations; options off: host object identical, ESP32 loaded sections
identical). Jobs: `verified/cxx/harness/gc_nodes.cc`, families
`gc-nodes-array`, `gc-nodes`, `gc-nodes-wide` (whole heap,
`mc-mutants/gc-nodes.sh`) and `gen-glue-apply` (minor, `gen.sh`),
properties and bounds in the harness's header; `gen_nodes.cc` keeps job 3
only. Other ESBMC pitfalls met on the way (a method call on a conditional
of two lists appends to a copy; integers that are no object's address do
not survive a round trip through a pointer) are in `verdict-apply.md`. The
verdicts of the registered jobs and mutants through `run.sh`
(the shared queue, `RUN_MC_JOBS=1`): `build/logs/mc-gen-fast.log`,
`mc-gen-slow.log` of the worktree (see 16.3). `mutation-check.sh --record`
was not run (the ledger is shared with the gate).

## 17. Consolidation and the trusted-text review (branch `gc/generational-consolidated`)

The side stack (stages D, C, F and the minor verdict application, branch
`gc/verdict-apply`) merged onto the main line (`wip/collector-proofs`), and
the findings of an independent review of T1, T2 and the two core texts
(`opentoit-sandbox-artifacts/trusted-review/README.md`) fixed. T1 and T2
stayed PROPOSED then (in force since 2026-12-19). Durable notes: `opentoit-sandbox-artifacts/gc-generational/
consolidated.md`.

### 17.1 A skipped full collection lost the full collection owed (finding 1)

`rust_gen_after_full` cleared `rust_gen_full_next_` before it looked at
whether the full collection had run. At the heap's limit, with the window
closed at the last old page's top, `copying_allocate_slow` reopens that
page's tail and sets the flag; if the next full collection is skipped (its
tables cannot be had), the flag was lost, the retry took a young page, and
a later minor collection ran while objects lay past the old page's used
words: T1's E6 (`old_ok`) false, their young referents neither kept nor
updated. Reproduced on the merged code (`tests/sandbox/rust-gc/
minor-test.toit tail-skip`, with the test knob below): verify mode stops
the VM ("slot ... holds ..., not an object of the heap"); without verify
mode the VM crashes (SIGSEGV).

**Fix** (`src/sandbox_gc.cc`): `rust_gen_after_full(ran, pages_since,
...)` takes the collector's results as values (so that the model-checker
job can call it); a skipped collection changes no generational state: the
flag stays, and so do the old pages, their used words, the page list, the
window and the pages taken since the last collection (`TwoSpaceHeap::
collect` had reset that count from the collector's spare page also for a
skipped collection: in this mode the count says whether the current page is
the last old page). The flag is cleared only after a full collection that
ran. One predicate, `rust_gen_minor_allowed` (`!rust_gen_full_next_ &&
rust_gen_active()`), decides both the policy in `collect` and a new first
check of `collect_minor`, which refuses (`MINOR_FALLBACK`, nothing read or
written) whatever the caller decided. Re-examined for the same class of
defect (generational state after a collection that did not complete): a
failed `rust_gen_reserve`/`rust_gen_old_reserve` and a Rust result of 0 or
`MINOR_FULL` return before anything is written (`gen-glue-reserve`,
`gen-glue-old-reserve`, the proved `gmin` frame); a collection of a heap
without pages that cannot get its first page is a skipped collection
(handled above); a full collection that cannot record its old pages turns
generations off for the heap (`rust_gen_ = false`, every later collection a
full one); with generations off the last kept page's tail is allocated
into without the flag, which is sound because `rust_gen_active` changes
only at a collection that ran (now stated in `rust_gen_minor_allowed`).

**Test knob** `TOIT_SANDBOX_GC_GEN_TAIL_SKIP=1` (hosts, the option on):
after each minor collection that closed the window at the last old page's
top, the next page request takes the heap's limit as reached (the tail
reopening), and the full collection after it is skipped as if its tables
could not be had (`SandboxRustCollector::collect`, the table-failure path).
`GCGEN2` counts skipped full collections (`skipped=`). The new ctest
`minor-test.toit-tail-skip` (verify mode) builds a chain whose nodes often
lie in such a tail and point to the next, young node: with the fix 737
minors, 686 full collections that ran, 679 tails reopened and 679 full
collections skipped, every node intact; with the old order (and without
`collect_minor`'s check) the FATAL above. The old order alone restored with
the new check in place still fails (both read the flag): the flag itself is
the safety condition, which the job below checks.

**Model-checker job** `gen-glue-skipped` (`CXXV_GEN_JOB=10`, fast tier,
16 s at LP64): from any state with one or two old pages, maybe a young page,
any window and any flag, a skipped full collection keeps every
generational field (property group `skipped`), so an owed full collection
stays owed and `rust_gen_minor_allowed` is false; a full collection that
ran then clears the flag (group `ran`; its result reduced to the heap's
first page: with kept pages to record, the card bytes it clears made ESBMC
run out of memory at 4 GB). Mutants: `gen-glue-skipped-order` (the review's
order put back), `-allowed` (a minor allowed whatever is owed), `-since`
(the count reset by the skipped collection), `-ran` (a full collection that
ran leaves it owed). The tail reopening setting the
flag (`copying_allocate_slow`, a large function) is reviewed, not extracted.

### 17.2 Scope: trusted heaps too, with E7 split into two named hypotheses (finding 2)

T1 did not say which heaps it covers, while `rust-inplace-minor-all` runs
minor collections on trusted heaps (the measurements of 15.5 and 16.1, the
ctest runs), and E7's justification covered only the verified core and
"the C++ primitives of the untrusted set". **Decision: keep trusted heaps
and say exactly what E7 rests on in each case.** Reasons: the goal is one
proved collector for every heap, replacing the C++ one on hosts and
devices; the trusted heaps (the system process, trusted containers, large
host programs) are where the minor collection pays (sections 15.5, 16.1);
restricting T1 to untrusted heaps would make `-minor-all` unsound by
definition rather than make anything safer. T1 now has two cases:
- **case U** (untrusted heaps; `rust-inplace-minor` selects only these):
  E7 is proved for the verified core's stores (stage D: every mutator of
  the heap view keeps `view::rs_inv`), and rests on the named hypothesis
  **H-CARDS-U** for the C++ an untrusted process reaches: its primitive
  part is `[prim_cards]` (all 150 primitives of the untrusted set: 97 by
  VeriFast, 11 by bounded ESBMC jobs, 42 unreachable Rust ports; under the
  hypothesis `covered`), the VM's own stores between primitives are
  reviewed;
- **case T** (trusted heaps; `-minor-all`): additionally **H-CARDS-T**, the
  trusted-only primitives and the trusted services keep the card invariant
  and nothing writes a process-heap reference into the program heap (as
  first written it also named the format-1 interpreter, which writes no heap
  the proved collector collects: section 17.7). Not
  proved. It is backed today by the default C++ generational collector,
  which relies on the same card marks for every trusted heap, and by the
  verify mode, which checks the invariant before every minor collection in
  the test suites (evidence, not proof). Section 17.8 adds **H-ROOTS-T**:
  E1-E5 (root completeness, well-formedness, exclusivity) for trusted
  heaps, whose approved backing covers untrusted heaps only.
The verify mode stays as it was: it checks the invariant itself before
every minor collection, in both cases (`minor-test.toit`, the sandbox
ctests and the `rust-gc-all` section in the minor mode). The selection
code is unchanged; `src/sandbox_gc.cc`'s header comment names the cases.

### 17.3 T1 and T2 rewritten to be true (findings 3-6, 9)

Section 9 holds the corrected texts; each clause is tagged with what backs
it (run-time check, theorem, model-checker job, VeriFast, review, or a
named hypothesis). The doc comment of `entry::derive_minor` is T1 word for
word; `entry_minor_ok` is unchanged (no formal clause changed: every
correction is in what the text claims about the C++ and how it is backed).
- E7's primitive part (finding 3) is the named hypothesis H-CARDS-U citing
  `[prim_cards]`, which the main line completed for all 150 primitives
  (stage E2), and what that covers; the VM's stores between primitives
  are tagged as reviewed.
- E6 (i) (finding 4): "no header word changed" is replaced by "no word of
  an old page changed in a bit an object's size depends on (`layout::lay`:
  the header's class tag and class id, an array's or stack's length word,
  the length bits of a string's or byte array's word 1), and no filler
  word": the finalizer bit (word bit 5), a string's hash code, a stack's
  top and a neutered byte array's external words do change; `lay` (the
  tiling) and the card scan (reference slots from `lay`) do not read them,
  nor does the C++'s `HeapObject::size` in the verify mode's walk.
- E6's run-time check (finding 5): `check_octx` is listed exactly (count,
  card divisibility, per page alignment, room, used words, no overflow);
  that `cdtab[p]` is the barrier's byte rests on `gen-glue-old-tables` and
  `remembered_card.render`, that the bytes exist on the metadata
  reservation (`gc-host-pages` on hosts).
- "No direct old-space allocation" (finding 6) is replaced by the true
  statement: the two paths that allocate into an old page (generations
  off; the reopened tail at the limit) and why no minor collection runs
  then (section 17.1; checked by `collect_minor`, model-checked by
  `gen-glue-skipped`).
- T2 (finding 9): young page `tn` is kept as the fresh page; the only words
  written at or above an old page's used words are chunk-end sentinels
  (the kept pages' new tops, `flush` at the closed window); acting on the
  node verdicts is model-checked (`gen-glue-apply`; the earlier report was
  ESBMC's, section 16.2), the callback path by the whole-heap `gc-nodes*`
  families; a skipped full collection changes nothing; the policy
  obligation is part of T2.

### 17.4 `Heap::set_word`'s contract tightened (finding 8)

The trusted contract (verified/core/TRUSTED.md, the remembered-set section, in force since 2026-12-19)
bounded neither `k` nor `v`: with `k` the header, an array's length word
or past the object, or `v` the word of no value, its ensures were false.
The requires now also say: the object is an instance or an array, `k >=
1` is one of its words (`is_word`) and not an array's length word, and `v`
is the word of a value of the model (`exists|val| abs::enc(addrs, val) ==
v`). The four callers in the checked loop establish it by their run-time
checks (by inspection; listed in TRUSTED.md). No verified code calls
`set_word`; the proofs are unchanged. `set_byte`'s implicit claim (it is
external_body with `&mut self`, so it claims `Heap::inv`, which grew with
`rs_held`) is now stated in the same entry: it holds because a byte
array's content byte is no reference (`obj_vals` has no blob bytes).

### 17.5 The `Heap::new` sentence withdrawn from the trusted text (finding 10)

The sentence appended to `Heap::new`'s derivation text claimed C++ facts
and a link to T1 that does not exist (T1 states E7 on the collector's own
model and never mentions the core's `young_base`). Making the link real
would need a new trusted claim pinning `young_base` at `Heap::new` and
after every call that may GC to the C++'s young boundary, in an object
order the core's model does not have: not without new assumptions beyond
T1. So the sentence left the trusted text: `Heap::new`'s derivation text
is the old, approved one, and a doc comment labelled "No formal content"
says what the ghost fields designate. What the core contributes to E7 is
stated in E7 itself: every verified store marks the card (proved for every
young boundary).

### 17.6 Device builds and checks

**Device builds unchanged.** The option is hosts only; every C++ change
of this section is under `TOIT_SANDBOX_RUST_GC_GEN`. The classic ESP32
firmware (format 2 on the core, sandboxes on, the IRAM settings of
gc-rust-floor), at the main line (bbc8ed6c3) and at this branch, without
and with Kconfig `TOIT_SANDBOX_RUST_GC`: 15 of 17 loaded sections
identical; `.flash.appdesc` differs in the git describe string only;
`.flash.text` in exactly four bytes, the verification epoch's word
(`e9d0cdb2` on the main line, `8593a53f` here: `view.rs`, an input of the
epoch, changed in stage D and in section 17.4, spec and comments only).
The device staticlib (`verified/vmverify/staticlib`, device profile, the
proved collector linked) for `xtensa-esp32-none-elf` and
`thumbv7m-none-eabi`: identical to the main line's after normalization
(`opentoit-sandbox-artifacts/gc-generational/cmpcode.sh`).

**Checks** (logs in the worktree's `build/logs/`, summary in
`opentoit-sandbox-artifacts/gc-generational/consolidated.md`):
`verified/check.sh --tests --slow --only verus,verus32,verus-cargo,
verus-gc,rlimit-margin,audit,audit-test,contracts,epoch,epoch-self-test,
spec-tests,no-python` passed (spec 1277, core 1381, core-split 1383 at 64
bits; 1277, 1383, 1385 at 32; the collector 651 at both widths; no
function above 50 % of its limit, no limit raised; `THEOREMS.txt`
unchanged); `verified/gc/check.sh` all sections passed; the sandbox ctests
and `sandbox-off` on the default build passed (189); on a host build with
the option, `tests/sandbox/rust-gc/` 7/7 (with `minor-test.toit-
tail-skip`), the sandbox ctests in `rust-inplace-minor-all` with verify
mode 198/199 (default policy) and 197/199 (generations forced on, a 32 kB
young space), the whole host ctest suite (`rust-gc-all` in
`rust-inplace-minor-all`, verify mode) 1302/1303: the failures are the
ones of stage C (`cli/large-array-chain-snapshot` times out at its 120 s
limit in verify mode, 3.1 s without; `net/http-read-all-test` runs out of
memory at its quota with a 32 kB young space), no verify-mode stop;
`render.sh --check` 86 ok; the model-checker pitfall guard and the
poly-view check clean; the fast-tier glue families `gen-glue*` and
`gc-nodes*` without failure. The device check (`cxx-device`) found two
gaps the side branch had not met: the gen-glue families whose code
depends on the page size or the struct layout had no device run and no
`device-coverage.txt` entry (now "reviewed": the option is hosts only),
and the harness's heap storage was a `char` array of `sizeof
(TwoSpaceHeap)`, a sizeof of a polymorphic class that the poly-view check
rejects (ESBMC may lay such a class out larger than Clang); it now comes
from `calloc`. With both, `verified/check.sh --tests --only cxx-device,
layout-device,counter-access,counter-access-self-test` passes.

### 17.7 The second review of the texts

A second independent review (`opentoit-sandbox-artifacts/trusted-review-2/
README.md`) found no soundness hole and confirmed the fix of 17.1 (it
attacked it again across generations on and off, the first collection,
the heap's limit, try-hard collections, collections of other processes and
preemption in a retry), but tags that claimed more than the cited job
exercises, and wording still false in details. Fixed:
- **Tags** (its finding 1). No tag names a job that does not run the
  claimed code. New jobs: `gen-glue-full` (`CXXV_GEN_JOB=11`): the branch
  of `rust_gen_after_full` that records the old pages after a full
  collection that ran (one or two kept pages, with or without the spare
  page, generations on or off, a records growth that may fail), with the
  card clearing stubbed by the contract `gen-glue-cards` checks of the real
  function; five mutants. `gen-glue-is-old` (`CXXV_GEN_JOB=12`): the VM's
  `rust_gen_is_old` answers exactly "on an old page" from the sorted starts
  alone, which is what `gen-glue-nodes` and `gen-glue-apply` take of their
  `is_old` stub; one mutant. `gen-glue-apply` now has a registered callback
  node too (`CXXV_NC=1`). The skip paths of `SandboxRustCollector::collect`
  are cited from `gc-rebuild-*` in the configuration without the option
  (on its skip paths the function differs with it only in the test knob's
  disjunct; section 17.8) and
  `TwoSpaceHeap::collect`'s sequencing with the option is tagged reviewed:
  a job over it with the option (the minor branch, the statistics, the
  after-full call) in the style of `gc_rebuild.cc` was not written.
- **Why the earlier job ran out of memory.** Not the card clearing: the
  harness built its `TwoSpaceHeap` in storage of bytes (a `char` array,
  then `calloc` for the poly-view check), so every pointer the function
  stored in it and read back (`rust_gen_old_`, `rust_gen_used_`) went
  through ESBMC's integer-to-pointer round trip, and writes through them
  became writes to any object. The heap is now declared and not defined
  (`extern TwoSpaceHeap heap_under_test`, as `gc_rebuild.cc`): an object of
  its type with arbitrary contents and no constructor. The recording branch
  then takes 47 s at LP64.
- **E6 (i)** (its finding 2): a byte array's word 1 does change on old
  objects (`neuter`, `resize_external` write `-1 - length`); `layout::
  ba_words` reads only whether it is above `usize::MAX / 2`, which stays
  so. A stack's top is read by the card scan (`lay`'s `lo`), at the
  derivation; a stack other than the running one whose top moved since the
  last collection ran since and was marked when it stopped running.
- **H-CARDS-T** (its finding 4): the format-1 clause was vacuous: the
  proved collector only collects format-2 heaps (`sandbox_copying_gc_
  wanted`); the review's sample of 11 trusted-only stores is cited as
  evidence, labelled a sample.
- **E7, the core** (its finding 5): the backing is the unconditional
  `card_marked(obj)` ensures of `set_field`, `set_element` and
  `array_copy` (n != 0), not the type invariant held for every young
  boundary (which a store into a higher id keeps without a mark).
- **E6 (ii)** (its finding 6): a `TOIT_DEBUG` build with
  `-Xshrink_stacks_a_lot` in verify mode shrinks old stacks in place in the
  verify walk; stated, with why the tiling survives (one-word fillers, no
  header moves).
- **`set_word`** (its finding 7): that `obj` is an object of the model and
  `v` a value's word rest on the checked loop's own unverified operand-
  stack integrity, not on heap integrity or `Heap::new`.
- **The counter-access gate** (its finding 3): it now also parses the
  hosts' `TOIT_SANDBOX_RUST_GC_GEN` configuration (`host-rgcgen`, reference
  `host-rgc`); `collect_minor` and `rust_gen_fresh_page` are listed
  writers of `Space::chunk_list_`, `rust_gen_relink` (which writes the list
  through the pointer `collect_minor` passes, unseen by the scan) is
  watched with its one caller; each line names its job; the self-test
  plants a writer only that configuration compiles.

**Claim, tag, and what the cited job exercises** (the jobs run the VM's
functions, extracted from src/; bounds as in section 16.2):

| Claim | Tag | What is exercised |
|---|---|---|
| E1, E8: the young table is the list's young pages, sorted | model-checked `gen-glue-young-table`; checked `check_ftab` | `rust_gen_young_table`, up to 2 old and 2 young pages, symbolic starts |
| E1-E5 for a trusted heap (case T): root completeness, well-formedness, exclusivity | assumed H-ROOTS-T | nothing beyond the verify mode's whole-heap checks after every collection (the approved backing of E1-E5 covers untrusted heaps only) |
| E4: an old key's callback node gets the queued kind, its VM node is left out | model-checked `gen-glue-nodes` (slow tier), `gen-glue-is-old` | `rust_gen_node_count_of`, `rust_gen_fill_nodes_of` with a harness `is_old`; `rust_gen_is_old` over up to 3 sorted starts |
| E6 `octx_ok` | checked `check_octx` | run time |
| E6 the tables from the records | model-checked `gen-glue-old-tables` | `rust_gen_old_tables`, up to 2 pages |
| E6 the records after a minor / a full collection | model-checked `gen-glue-relink` / `gen-glue-full` | `rust_gen_relink`, up to 3 + 3 pages / `rust_gen_after_full`'s recording branch, 1-2 kept pages, the card clearing by job 5's contract |
| E6 the card bytes: the right byte; they exist | VeriFast `remembered_card.render`; model-checked `gc-host-pages` (bounded), reviewed | the barrier's address; the hosts' page allocator |
| E6 `old_ok`: no minor while an object lies past an old page's used words | checked (`collect_minor`'s first test); model-checked `gen-glue-skipped`, `gen-glue-full`; `gc-rebuild-*` without the option; reviewed | `rust_gen_after_full` (both branches), `rust_gen_minor_allowed`; `SandboxRustCollector::collect` and `TwoSpaceHeap::collect` without the option; the sequencing with it and the flag's setting in `copying_allocate_slow`: reviewed |
| E6 `otiled` at the last collection; (i)-(iii) since | proved (tiling); reviewed; model-checked (iii) | theorems; source review |
| E7 the running stack's place and card | model-checked `gen-glue-running`; proved `grun::lemma_rs_running` | `rust_gen_find_running` (address arithmetic) |
| E7 no young object after a collection (T2), so any card state is a remembered set; the cards cleared are the heap's own | proved `gen::lemma_rs_empty_young` (the second part only); model-checked `gen-glue-cards`, `gen-glue-full`; reviewed | `rust_gen_clear_cards` on one page; the pages a full collection clears; the pages `collect_minor` clears: reviewed |
| E7 the core's stores | proved | `set_field`, `set_element`, `array_copy` ensure `card_marked(obj)` |
| E7 the C++ of an untrusted process | assumed H-CARDS-U | `[prim_cards]`: VeriFast and bounded ESBMC per primitive; the VM's other stores reviewed |
| E7 the C++ of a trusted process | assumed H-CARDS-T | a sample of 11 stores (9 trusted-only); the default collector; verify mode (the card half, not the program heap) |
| E9 the buffers | reviewed; model-checked `gen-glue-reserve` | `rust_gen_reserve` |
| T2 roots written back; sentinels; mark bits; no word below the used words (but the debug shrink) | reviewed | |
| T2 verdicts | model-checked `gen-glue-apply` (with `gen-glue-is-old`; LP64 in the slow tier), `gc-nodes*` | `rust_gen_apply_verdicts_of`: 1 registered, 1 queued, up to 2 VM nodes, harness `is_old`; the shared callback path |
| T2 relink, each freed page once, no page added | model-checked `gen-glue-relink` | `rust_gen_relink` |
| T2 fresh page, window closed | model-checked `gen-glue-fresh` | `rust_gen_fresh_page` |
| T2 failures change nothing | proved (frame); model-checked `gen-glue-reserve`, `gen-glue-old-reserve`; reviewed | growth failures; `collect_minor`'s early returns reviewed |
| T2 after a full collection that ran | model-checked `gen-glue-full`, `gen-glue-fresh`; `gc-rebuild-*` without the option | as E6, the records' growth and its failure included; the window over the empty spare page: `SandboxRustCollector::collect` |
| T2 a skipped full collection | model-checked `gen-glue-skipped`; `gc-rebuild-*` without the option; reviewed | as E6 `old_ok` |
| T2 the policy obligation | checked; model-checked `gen-glue-skipped`, `gen-glue-full`; reviewed | as E6 `old_ok`; that no other code clears the flag: reviewed (its one assignment of false) |

### 17.8 The third review of the texts

A third independent review (`opentoit-sandbox-artifacts/trusted-review-3/
README.md`, read-only, at 478086ca2) found no soundness hole and no code
to change, but wording to fix (its findings A-J). Fixed, wording only (no
formal clause and no code changed; `entry_minor_ok` is unchanged):
- **A, H-ROOTS-T.** Case T extended the approved clauses E1-E5 to trusted
  heaps without saying so: their approval (TRUSTED.md sections 5 and 10,
  `sandbox_gc_roots`) covers the heaps of untrusted processes only. T1
  now names the hypothesis **H-ROOTS-T** (root completeness, the heap's
  well-formedness between collections and exclusivity for trusted heaps:
  not proved, not argued beyond the untrusted case; evidence: the verify
  mode's whole-heap checks), in its opening, at E1-E5 and in the tag
  legend; T2 says that its root write-back on a trusted heap rests on it.
- **B-F, T2.** The records' growth and its failure are part of
  `gen-glue-full` (mutant `gen-glue-full-room`); the window over the empty
  spare page is `SandboxRustCollector::collect`'s (`gc-rebuild-*` without
  the option); "only a full collection that ran clears the flag" is split
  into what `gen-glue-skipped` and `gen-glue-full` check
  (`rust_gen_after_full` clears it only when the collection ran) and the
  reviewed fact that no other code clears it; the node bounds are spelled
  out, and `gen-glue-apply/LP64` and both `gen-glue-nodes` jobs are noted
  as slow-tier jobs, which the gate does not run; `verify_minor_after`'s
  walks shrink stacks in place in the debug configuration of E6 (ii), as
  `verify_minor_before`'s do.
- **G, H, `set_word`.** Its doc comment no longer says that the ensures
  keep `Heap::inv`: they imply its remembered-set clause
  (`view::lemma_set_word_rs`); the rest is the body's claim, as for every
  external_body `&mut self` function. The stale row of
  `verified/core/TRUSTED.md` section 0 that listed `set_word` among the
  accessors without ghost content is corrected.
- **I, J, T1.** `gen::lemma_rs_empty_young` proves that with no young
  object any card state is a remembered set; that no object is young is
  T2's. The core's stores are cited by function, not by line.
  `SandboxRustCollector::collect` differs with the option only by the
  test knob on its skip paths (it also stores `chunks_` and `tused_`,
  after both). The sample of 11 stores has 9 trusted-only ones. The
  verify mode checks H-CARDS-T's card half only, not the program heap.
  E6 (a) also names generations off because the records could not grow;
  T2 notes that the stress test mode may move the allocation limit within
  the current page after a skipped full collection. The header of the
  harness `gen_nodes.cc` says 0 or 1 registered callback nodes, as the
  code makes.
