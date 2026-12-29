# The minor collection with the sweeping and evacuating full collections (stage S3)

## Status since 2026-12-26 (read first)

The commit of 2026-12-26 (ce4e03ced) replaced both collections this
document combines and removed the evacuation; the combined mode
`rust-minor-sweep[-all]` now combines `scav_run::scavenge_minor`, proved
memory-safe only, with `freelist::collect_sw_fl`, proved to be a spec
collection (docs/sandbox-guarantee.md section 2.8). For this document, per section:

- Section 3 (the handover proofs, `gsweep::theorem_sw_next_minor`,
  `gnext::theorem_chain_after_sweep` and the others): the proofs still
  verify, but they are about the removed collections; no product path
  calls the code they describe.
- Sections 1, 2 and 4 to 8 (the merge, design, glue, tests, measurements,
  the clauses, the combined model-checker jobs, the policy): about removed
  code, knobs and jobs. **Section 7.1 (the clauses the combination adds,
  as part of T1/T2 and SWEEP.md 6.1 / EVACUATE.md 9.8) is not in force for
  any code.** Its harness `verified/cxx/harness/gen_sweep_glue.cc` is
  still in the tree, but no job runs it.

## Historical: describes the collector before 2026-12-26; not in force

Branch `gc/gen-sweep` (a SIDE branch, hosts only; everything it adds to a
trusted text was PROPOSED then; in force since 2026-12-19 by independent
review, section 7.1). Durable copy, scripts and logs:
`opentoit-sandbox-artifacts/gc-gen-sweep/`.

Tags: **[proved]** (Verus, 64 and 32 bits, with and without the host
features), **[measured]** (script and log named), **[tested]**,
**[reviewed]**, **[estimate]**.

## 0. Short version

- **Merge.** `gc/evacuate-e5-review` + `gc/outside-words` (crate only, no
  conflict) + `gc/generational-consolidated-2` (13 conflicted files, every
  one "both sides added": both kept). The generational modules needed no
  change for the per-collection lookup argument `Lk`: the minor collection
  reaches the marker only through `icollect::collect_ip`, which computes
  `lk` itself (section 1).
- **Design.** The minor collection needs of the old space exactly what a
  sweep and an evacuation leave: pages tiled by objects and one-word
  fillers up to their used words, cards that over-approximate the
  remembered set (none is needed right after a full collection: no object
  is young), old pages in a known order. Promotion does not allocate in
  old space: the kept young pages BECOME old pages, so the sweep's holes
  are never allocated into by a minor collection (section 2).
- **Proved** (`src/gsweep.rs`, new): `theorem_sw_next_minor` and
  `theorem_ev_next_minor`: after `sw_done` / `ev_done`, every old space the
  glue can hand over (any injective selection of the table's pages that
  contains every page with a non-zero new top, used words the new tops,
  objects at their places) is `otiled`, `obounds`, `oapart`: T1's E6 tiling
  when the last collection was a sweep or an evacuation. Finding:
  `evst::lemma_ev_tiled`, stated "for the next minor collection", needed
  `mbk_ok(hf, mk)`, which `ev_done` did not export: `ev_done` gained that
  conjunct (from the trace's `mark_base`; a strengthening of a proved
  statement, no trusted text changed) (section 3).
- **Glue.** Modes `rust-minor-sweep[-all]`, `rust-minor-evacuate[-all]`
  (CMake `TOIT_SANDBOX_RUST_GC_GEN` with `_SWEEP` / `_EVACUATE`). A
  collection is a minor one by the minor modes' rules, else a full one
  whose kind the sweep modes' unchanged policy decides. `apply_sweep`
  hands the pages with a non-zero top over as the old pages (section 4).
- **A speed fix found by the measurement** (e89f7746c, proved, host
  feature `mark-scan`): `places` searched for each line's next object up
  to the page's end, quadratic on the minor collection's sparse young
  pages; the search now ends at the line. Minor collections -60 % on
  large 8 (section 6.3).
- **Measured** (section 6): total GC of the combined modes 0.22-1.71x the
  C++ collector's (cycles); within 1.3x on 7 (sweep) / 6 (evacuate) of 9
  workloads, NOT on 2 x large 8 and 3 x large 32 (and large 8 for the
  evacuate mode: 1.33x). The combined evacuate mode's longest pause is
  at or below the evacuate policy's everywhere. The card scan costs the
  same over swept pages as over compacted ones. **Next stage**: section 7.
- **Policy** (section 8, branch `gc/gen-sweep-policy`): the benchmark set
  had no small heap, where the combined modes spent 20-75x the C++
  collector's GC instructions (generations off under 1 MB, every
  collection a compaction). New defaults of the combined modes only:
  generations at every size, sweeps at every size, evacuation at the
  sweep's waste divisor; no reviewed rule, proof or extracted function
  changed. Large 8 1.05-1.07x, 3 x large 32 1.13x, 2 x large 8 1.41-1.43x
  in instructions (0.81-1.03x in cycles); the small heaps 0.4-9.7x; memory
  above the C++'s on most workloads (section 8.4). What remains is page-
  granular promotion, the minor collection's fixed cost and the page
  lookup (8.8).

## 1. The merge

Commits: `163b6b5b2` (merge of `gc/outside-words` 5353b3d8b: no conflict;
`verified/gc/check.sh --only verus,verus32`: 892 / 899 verified at both
widths), `fee1d8295` (merge of `gc/generational-consolidated-2`
5447d5a63).

Conflicts (all "both sides added at the same place"; both kept):
`src/sandbox_gc.cc` (10 regions; git's line matching interleaved the two
1000-line glue blocks, so the file was rebuilt by a three-way merge
against a base that already contained the minor block: the sweep/evacuate
glue first, then the minor glue, then the hunks of both in
`TwoSpaceHeap`), `verified/gc/src/entry.rs` (the same method:
`collect_sweep`, `collect_evacuate`, then `DerivedMinor`/`derive_minor`/
`collect_minor`; the C entries likewise), `lib.rs`, `verified/gc/
Cargo.toml` (features `sweep`, `evacuate`, the host features, `minor`),
`verified/vmverify/staticlib/Cargo.toml`, `src/CMakeLists.txt`,
`verified/CMakeLists.txt` (`sandbox-gc-host` on hosts, plus
`sandbox-gc-gen`), `verified/TRUSTED.toml` (the entries of both),
`verified/cxx/annotated/counter-access.txt` (the sweep's `collect` line
kept, the minor lines added), `counter-access-check.sh` (configurations
`host-rgc-sweep`, `host-rgc-evac`, `host-rgcgen`, each with its own
reference), `model-check-jobs.sh` (comment), `verified/gc/PROGRESS.md`,
`verified/THEOREMS.txt` (regenerated by the audit).

`Lk` (`plk.rs`): no generational module calls a function whose signature
changed. `gmin::minor_collect` calls `icollect::collect_ip`, which takes no
`Lk` and computes it after `check_ftab`; `gscan`'s own lookups use
`space::find_page`/`is_young`, unchanged (TIME.md 11.2 lists `gscan` as
not converted). The crate verified unchanged after the merge: 907 / 914
(plain / host features) at 64 and 32 bits.

Verification epoch after the merge, recomputed with `cmake -DMODE=update
-P verified/verification-epoch.cmake`: **668b7f77** (the generational
side's; the sweep side changed no epoch input).

Mutant ledger: no conflict, no line taken from either side. Because the
merged `src/sandbox_gc.cc` and `verified/cxx/harness/gc_nodes.cc` are
neither side's text, every mutant whose harness includes them changed its
hash. `mutation-check.sh` on the merge (log `logs/mutation-check.log`,
list `logs/merge-unrecorded-mutants.txt`): 118 mutants without a recorded
killed run of their current text (93 fast tier, 25 slow tier), in the
filters `gc-rebuild`, `gc-rebuild-empty`, `gc-rebuild-two`,
`gc-rebuild-sweep`, `gc-rebuild-sweep-two`, `gc-rebuild-evac`,
`gc-rebuild-evac-slots`, `gc-nodes`, `gc-nodes-array`, `gc-nodes-wide`,
`gen-glue` (all of its families: `-full`, `-skipped`, `-relink`, `-fresh`,
`-cards`, `-apply`, `-young-table`, `-running`, `-reserve-free`,
`-old-tables`, `-old-reserve`, `-nodes-old`, `-is-old`) and
`heap-quota-rust` (`-trusted`, `-size`, `-refund`, `-page`, `-old`,
`-failed-external`, `-evac-trusted`): these must be re-run and
re-recorded by the owner (`run.sh <filter>`, `run.sh --slow <filter>`,
then `mutation-check.sh --record`; not done here). One more failure is
pre-existing on `gc/evacuate-e5-review` (its harness `gc_rebuild.cc` and
`mutation-coverage.txt` are unchanged by the merge): the property group
"table" of `gc_rebuild` has no mutant.

Checks on the merge: `verified/gc/check.sh` (all sections: Verus 907 /
914 at both widths, audit 3 entries, 39 tests per width, no-panic),
`verified/check.sh --only verus,verus32,verus-cargo,verus-gc,
rlimit-margin,audit` (passed; spec 1277, core 1381 / 1383, cargo 1950 /
1277 / 1381), `render.sh --check` (86 ok), the host build with every
option (`TOIT_SANDBOX_RUST_GC`, `_SWEEP`, `_EVACUATE`, `_GEN`), and the
sandbox ctests with `TOIT_SANDBOX_GC_VERIFY=1` in each mode of either side:
`rust-inplace-all`, `rust-inplace-minor-all`, `rust-sweep-all`,
`rust-evacuate-all` (the last two with `SWEEP_MIN_KB=0`): 204/204 each.

## 2. Design

### 2.1 What the minor collection requires of the old space

`gmin::minor_collect`'s precondition, old-space part (T1's E6, E7):
`octx_ok` (checked at run time), `otabs_ok` (the tables), `old_ok` (every
object outside the young pages located on an old page below its used
words, at its address, apart), `owords_ok`, **`otiled`** (old objects and
one-word fillers tile each old page from 0 to its used words), `cshape`
(card bytes exist), and `rs_ok(h, rem_bytes(ol, cp))` (E7). T1 derives
`otiled` from "when the last collection that ran returned, this was a
theorem" plus "no header, length or filler word of an old page changed
since" (E6 (i), reviewed) and the protocol's order of pages (E6 (iii)).

What a sweep / evacuation must therefore leave: (a) every kept page tiled
up to its new top; (b) the kept pages handed over as the old pages with
the new tops as used words; (c) no object beyond an old page's used words
while minor collections may run (the fresh-page rule); (d) cards that
over-approximate the remembered set.

- (a) is exactly what `sweep::lemma_swept_otiled` and
  `evst::lemma_ev_tiled` state, for an old space that is the WHOLE page
  table (`oc.no == c.nf`, used words the new tops). Their conclusions are
  literally `gscan::otiled` (plus `tiling::obounds`, `tiling::oapart`),
  the predicate `gmin::minor_collect` requires and `tiling::
  theorem_next_old_tiled` concludes after a minor collection. Two gaps
  closed by `src/gsweep.rs` (section 3): the glue does not hand over the
  whole table (pages with top 0 are freed, or one is kept as the fresh
  page), so a selection lemma is needed; and `lemma_ev_tiled`'s hypothesis
  `mbk_ok(h, mk)` was not among `ev_done`'s conjuncts.
- (b) after a compaction the kept pages are a dense prefix `0..tn` of the
  table. After a sweep they are the pages with a non-zero top in table
  order (`apply_sweep`'s list, SWEEP.md 6.1 (S3)); `rust_gen_after_full`
  read `chunks[0..tn)`, so `apply_sweep` now moves those pages to the front
  of its tables in table order (then the spare page) when generations are
  on, and the collector reports their number (`gen_kept()`).
- (c) the fresh-page rule (T2) is unchanged: after a full collection with
  generations active the young space starts on the kept spare page (after
  a sweep: the page of top 0 that `apply_sweep` kept, SWEEP.md (S3)) or
  the window is closed at the last old page's top (`rust_gen_fresh_page`).
  SWEEP.md (S4)'s "else the last page with a non-zero top, with the top at
  its new top" is replaced, with generations active, by that closed
  window; with generations off (old space under `GEN_MIN_KB`) (S4) holds
  as it is (no minor collection runs: `rust_gen_minor_allowed`).
- (d) the full collection collects every page, the tail nursery's young
  pages included (they are pages of the one page list): afterwards no
  object is young, every survivor is on a kept page that becomes old, and
  any card state is a remembered set (`gen::lemma_rs_empty_young`).
  `rust_gen_after_full` clears the kept pages' cards and the spare page's
  (as after a compaction); with a sweep nothing moves, so a card that was
  dirty would only cost a scan, but clearing keeps the card state as T2
  states it.

### 2.2 Promotion and allocation

The minor collection does not copy survivors into old space: it compacts
the young pages in place (`collect_ip` over the young pages) and the kept
young pages become old pages, appended after the old ones
(`rust_gen_relink`). So the question "after a sweep the old space has
fillers and allocation continues only at the last page's top or an empty
page: is that enough?" has the answer: nothing allocates into old space,
neither the mutator (young pages, the fresh-page rule) nor promotion
(whole pages change generation). The sweep's holes stay unused until a
compaction (as without generations: SWEEP.md's option (a), no free
lists); the waste rule of the sweep policy decides when that is. After an
evacuation the target pages are dense and old, the evacuated pages have
top 0 and are freed (or one is the fresh page).

### 2.3 Fillers and the card scan

`gscan::scan_page` already walks fillers: `otiled` admits one-word
fillers, and the walk steps over a filler word one word at a time
(`lemma_filler_step`). Nothing new is needed for correctness. Cost: a
dirty old page with long filler runs is walked word by word through them
(at most `pw - 1` steps per page; a clean page costs one look at its card
bytes, `page_clean`). Measured in section 6.3 (SWEEP.md gate criterion 3).

### 2.4 Policy

- A collection is a minor one exactly when the minor modes say so
  (`TwoSpaceHeap::collect`: not trying hard, `rust_gen_minor_allowed`, the
  heap's external room above a page). Otherwise it is a full one, and
  `rust_sweep_decide` decides sweep / evacuation / compaction with every
  rule unchanged: try-hard compacts (the reason a heap's refusals are
  compaction's: the sweep review's F4), a heap collected for another
  process compacts, bounds and quota compact (for a trusted heap without
  the growth mark: the bound rule, SWEEP.md 6.1), small heaps compact
  (`SWEEP_MIN_KB`, 0 in the combined modes since section 8), the
  waste rule (and in the evacuate modes the evacuation rule with
  `rust_evac_room`'s quota and floor margin, the evacuation review's B4,
  B5) decides the rest.
- A minor collection takes no page (no target pages; the minor glue frees
  young pages only), so no rule of the reviews is weakened by it; the
  evacuation's target pages are taken only by full collections, as
  before.
- `copying_waste_` (the fillers' bytes) is subtracted from the used bytes
  until the next compaction, as in the sweep modes; the minor glue's young
  bytes add it back (`collect_minor`: `young_bytes_`), since
  `rust_gen_old_bytes_` counts the old pages' used words including the
  fillers.

## 3. Proved [proved]

`src/gsweep.rs` (new, 9 items):

- `pm_ok(nf, tus, pm)`: the selection `pm` of table pages is injective,
  within the table, and contains every page with a non-zero new top.
- `selected(..)` and `lemma_otiled_select`: tiling, bounds and
  disjointness survive an injective selection of the pages that keeps
  every located object.
- `sw_next_old` / `sw_next_tiled` / `theorem_sw_next_minor`:

  ```rust
  pub proof fn theorem_sw_next_minor(c, h, st, rptr, rv, nodes, nm, ncb, nn, tused, mk, lw)
      requires sw_done(c, h, st, rptr, rv, nodes, nm, ncb, nn, tused, mk, lw),
      ensures exists|hf: H| hf.loc == h.loc && hf.objs.len() == h.objs.len()
                  && #[trigger] sw_next_tiled(c, hf, mk, st),
  ```

  where `sw_next_tiled(c, hf, mk, st)` says: every old space `(oc2, h2,
  ol2, op2)` with a selection `pm` (`pm_ok`), used words `st.tus[pm[i]]`,
  the marked from-space objects of `hf` located on the selected page of
  their page at their offset with their sizes, and the pages' words after
  the sweep (`st.tp`), is `otiled`, `obounds` and `oapart`.
- `ev_next_old` / `ev_next_tiled` / `theorem_ev_next_minor`: the same from
  `ev_done`, the objects at their places under the evacuation's placement
  `pl` (requires `ctx_ok(c)`, which `collect_ev`'s caller has).
- `evst::ev_done` gained `mbk_ok(hf, mk)` (proved in `lemma_ev_intro` from
  the trace's `mark_base`); `lemma_ev_sw` and `evbridge2` choose with it.

What these theorems do NOT cover, as `tiling::theorem_next_old_tiled`
does not: the time between the full collection and the next minor
collection (T1's E6 (i)-(iii), reviewed), and the address part of
`old_ok` (an object's address is its page's start plus its offset: E6's
`otabs_ok`/`old_ok`, model-checked for the minor glue's tables). The
description `sw_next_old` asks the glue for exactly what `apply_sweep`
and `rust_gen_after_full` do (section 2.1 (b)).

Checks: `verified/gc/check.sh --only verus,verus32,audit,test`: **914
verified (plain) / 921 (host features) at 64 and 32 bits**, 0 errors (907
/ 914 before: +7); audit unchanged (no `assume`, `admit`,
`external_body`, no TRUSTED.toml change, no rlimit raised); 39 tests per
width.

Then (e89f7746c) `mscan::next_marked_lim`: `next_marked`'s contract below
a limit (`k0 <= r <= lim`, no mark in `[k0, r)`, `r < lim ==>` marked),
by whole mark words as `next_marked_tz`; `places::do_line` calls it with
the line's end (or `e` when an object reaches past the line) under the
host feature `mark-scan`, `next_marked` otherwise (the device statement
is the same text). `verified/gc/check.sh`, all sections: **918 / 925
verified at both widths**, audit unchanged, 39 tests per width, no-panic
code sizes unchanged.

Stress (`scripts/bench_crate.sh`, widths 64 and 32, crate names lib /
toit_gc / zzz, Z3 seeds 0-3, with and without the host features): see
section 5.1. Device staticlib: section 5.1.

## 4. Glue (hosts only)

`src/sandbox_gc.cc`:

- Modes `rust-minor-sweep`, `rust-minor-sweep-all` (CMake
  `TOIT_SANDBOX_RUST_GC_GEN` and `_SWEEP`), `rust-minor-evacuate`,
  `rust-minor-evacuate-all` (with `_EVACUATE`): `rust_gen_`, `rust_sweep_`
  (and `rust_evac_`) all set. The tail-nursery prototype's guard (`gen_ &&
  rust_sweep_` FATAL) stays: the prototype is not combined.
- `apply_sweep`: with generations on, the pages with a non-zero top go to
  the front of `chunks`/`tused` in table order, then the spare page;
  `gen_kept()` is their number (after a compaction `tn_`).
  `TwoSpaceHeap::collect` passes `gen_kept()` to `rust_gen_after_full`.
- `collect_minor`: the young bytes add `copying_waste_` back (statistics
  and the freed-share rule only).
- Verify mode (`TOIT_SANDBOX_GC_VERIFY=1`): after every full collection
  with generations, `rust_gen_after_full` checks that the old records are
  the page list's first pages, that every old page is tiled by objects and
  fillers up to its used words, and that its cards are clear; before every
  minor collection the generational checks (the remembered-set invariant
  for every old object, now stepping over fillers as the card scan does,
  and the tiling); after it the whole-heap checks, in which a filler is no
  object (a reference to a filler fails, as in the sweep's own check); and
  after every sweep or evacuation the sweep's checks (`verify_sweep`).
- Test knobs: `TOIT_SANDBOX_GC_GEN_FULL_EVERY=N` (every N-th collection
  that would be a minor one is a full one, not trying hard) and
  `TOIT_SANDBOX_GC_SWEEP_FORCE=cycle` (the decisions left to the size and
  waste rules cycle sweep, evacuation, compaction).

## 5. Tests and checks

Logs in `logs/` (ctest-*.log, ctest-summary.txt). Verify mode
(`TOIT_SANDBOX_GC_VERIFY=1`) in every run; `SWEEP_MIN_KB=0` in all.

- `minor-test.toit` in the combined modes (`paths`, `buffer`, `stress`,
  `tail-skip`, each in `rust-minor-sweep-all` and
  `rust-minor-evacuate-all`, with `GEN_FULL_EVERY=5` and
  `SWEEP_FORCE=cycle`): 8/8 [tested]. The `stress` run interleaves minor
  collections with sweeps, evacuations and compactions and checks every
  old-to-young reference after each collection; one run counted 210
  minor collections, 19 sweeps, 19 evacuations (14 of them moved words)
  and 29 compactions (`[rust-sweep]` trace).
- Sandbox ctests, default policy, at the glue commit bfaefb8a4:
  `rust-minor-sweep-all` and `rust-minor-evacuate-all` 211/212 each; the
  failure is `cli/large-array-chain-snapshot`, a timeout at its own 120 s
  limit (the verify mode's known slowness, also in the minor mode,
  GENERATIONAL.md 17); alone it passes in 111 s (sweep) and times out at
  120.2 s (evacuate) on this loaded machine.
- The same with the minor collection forced on at every size
  (`GEN_MIN_KB=0`, `YOUNG_KB=32`) and `GEN_FULL_EVERY=5`,
  `SWEEP_FORCE=cycle`: 211/212 each, the same timeout; no verify-mode
  stop anywhere.
- Final runs at the head (all six proved modes, and the forced combined
  ones): section 5.1.

### 5.1 Final checks at e89f7746c

- Sandbox ctests (212 with the new ones), verify mode: `rust-inplace-all`,
  `rust-sweep-all`, `rust-evacuate-all` 212/212; `rust-inplace-minor-all`,
  `rust-minor-sweep-all`, `rust-minor-evacuate-all` 211/212 (the same
  `large-array-chain-snapshot` timeout, which the minor mode has on its
  own branch too); forced (`GEN_MIN_KB=0`, `YOUNG_KB=32`,
  `GEN_FULL_EVERY=5`, `SWEEP_FORCE=cycle`) `rust-minor-sweep-all` and
  `rust-minor-evacuate-all` 211/212, the same timeout.
- The whole host ctest suite (`verified/check.sh --only rust-gc-all`,
  verify mode, every format-2 process): `rust-minor-evacuate-all`
  1315/1316 (528 s), the same timeout;
  `rust-minor-sweep-all` 1315/1316 (127 s), the same timeout.
- Proof stress at e89f7746c (`logs/bench.log`, `logs/bench-host.log`;
  widths 64 and 32, crate names lib / toit_gc / zzz, seeds 0-3, 24 runs
  each): 0 failures with and without the host features; `gsweep` at most
  0.7 % of the 30 M limit, `next_marked_lim` 1.5 %, `do_line` 18.4 %.
  But with the host features `places::do_obj` (unchanged) took **59.1 %**
  in one run (32 bits, crate name zzz, seed 1; 8-22 % in the other 23),
  and 14.3 % in the same configuration at bfaefb8a4
  (`logs/bench-pre-w32zzz1.log`, `bench-head-w32zzz1.log`):
  deterministic, caused by the `places` module's new text around it, not
  by its own proof. Fix: `#[verifier::spinoff_prover]` on `do_obj` (a
  prover of its own, as `evplace`, `fin`, `inplace` and `statement` do
  for some functions; no rlimit raised): 20.1-20.8 % in that seed for
  all three crate names at both widths (`logs/bench-head2.log`). The
  stress of the final text (87be6a6c5; `logs/bench3.log`,
  `logs/bench3-host.log`): 0 failures in 48 runs; largest share 41.1 %
  without the host features (`places::lemma_inner_step`), 39.8 % with
  them (`fin::fin_node`); `do_obj` at most 33.9 %, `do_line` 16.3 %,
  `next_marked_lim` 1.5 %, `gsweep` 0.7 %.
- Device staticlib (`gc-generational/cmpcode.sh` against
  `gc/generational-consolidated-2` 5447d5a63, whose device code includes
  stage D's barrier): xtensa-esp32 and thumbv7m "identical after
  normalization" at bfaefb8a4 (`logs/cmpcode.log`) and at e89f7746c
  (`logs/cmpcode-final.log`) and at 87be6a6c5 (`logs/cmpcode-head.log`).
- `verified/check.sh --only verus,verus32,verus-cargo,verus-gc,
  rlimit-margin,audit` at 87be6a6c5: passed (spec 1277, core 1381 / 1383
  (64) and 1383 / 1385 (32), cargo 1277 / 1381, gc 918 / 925; no function
  above 50 % of its limit outside RLIMIT.toml; THEOREMS.txt unchanged).
- `render.sh --check` (on the merge): 86 ok. `counter-access-check.sh
  --host-only` at the head: the four host configurations parse; its one
  failure is the device-only table line of `rmt_esp32.cc`, which a
  host-only run cannot find (`logs/counter-access.log`).

## 6. Measurements [measured]

Method: the time study's (TIME.md section 1): measurement copies
`build/msrc-fix` (e89f7746c, the head's code) and `build/msrc-base`
(bfaefb8a4, before the `places` change), each with the time study's
glue (`scripts/mk-msrc.sh`: per-phase ticks, a perf_event group per
thread, user mode: cycles, instructions, branch misses, L1D, L2 or dTLB
misses) plus `scripts/minor-glue.pl` (the counters per phase of every
proved minor collection: gather = the card scan, then `collect_ip`'s
check, trace, places, finish, then the write-back). One `GC1` line per
collection of every heap (`t=s`: a C++ scavenge or a proved minor
collection; `t=f`: anything else). Workloads `trusted-load.toit` large
8/32/128, mixed 32/128, hog 3 and `multi-load.toit` (2 x large 8, 4 x
mixed 8, 3 x large 32). Modes: `gen` (the C++ generational collector as it
decides), `minor` (`rust-inplace-minor-all`: proved minor collections
with proved compactions: the generational branch's mode), `sweep`,
`evac` (`rust-sweep-all`, `rust-evacuate-all`: no minor collection),
`msweep`, `mevac` (`rust-minor-sweep-all`, `rust-minor-evacuate-all`: the
combined modes). Five streams pinned to CPUs 22-30 (one each), the two
builds and all modes interleaved per spec and repetition (`scripts/
matrix.sh`); 3 runs per mode (large 8: 11, large 32: 7, extra
interleaved runs of gen, minor, msweep, mevac). **Load 54-81 on 32
hardware threads throughout** (another session's model-checker jobs and
this stage's proof stress): cycles carry the noise of TIME.md section 1
(+-20 %, worse in pairs); instructions are exact. `scripts/gcsum.awk`:
medians over the runs of each run's sums. Logs
`logs/m-msrc-{fix,base}-{A,B,C,D,M,L1,L2}`, summaries
`logs/summary-{fix,base}.txt`, the minor collection's phases
`logs/minor-phases.txt`.

### 6.1 Total GC per run, the C++ collector = 1 (Mcycles; Minstr in parentheses)

| workload | C++ (gen): Mcyc, Minstr | minor (compacting + minor) | sweep | evac | **msweep** | **mevac** |
|---|---|---|---|---|---|---|
| large 8 | 206, 303 | 1.67 (1.85) | 15.0 (7.7) | 18.8 (11.1) | **1.18 (1.20)** | **1.33 (1.26)** |
| large 32 | 908, 1477 | 1.09 (0.96) | 4.70 (2.59) | 5.97 (2.85) | **1.01 (0.70)** | **0.98 (0.76)** |
| large 128 | 3974, 7017 | 0.88 (0.76) | 2.37 (1.23) | 2.60 (1.30) | **0.70 (0.53)** | **0.80 (0.60)** |
| mixed 32 | 1894, 2314 | 0.31 (0.41) | 1.19 (1.12) | 1.42 (1.31) | **0.23 (0.24)** | **0.22 (0.25)** |
| mixed 128 | 4198, 6281 | 0.37 (0.42) | 1.57 (0.82) | 1.51 (0.93) | **0.32 (0.31)** | **0.35 (0.34)** |
| hog 3 | 7562, 14368 | 0.67 (0.31) | 0.73 (0.15) | 0.76 (0.15) | **0.57 (0.23)** | **0.57 (0.23)** |
| 2 x large 8 | 400, 604 | 2.55 (2.85) | 20.4 (15.7) | 23.0 (16.9) | **1.71 (1.66)** | **1.58 (1.75)** |
| 4 x mixed 8 | 5564, 6515 | 0.30 (0.40) | 1.89 (2.21) | 2.25 (2.49) | **0.25 (0.25)** | **0.29 (0.30)** |
| 3 x large 32 | 2480, 3844 | 1.61 (1.78) | 6.56 (5.47) | 6.55 (5.31) | **1.36 (1.21)** | **1.56 (1.33)** |

The C++ collector's collections per run: 4000-30000 scavenges and 9-77
old-space collections; the proved minor modes: 60-470 minor collections
(young space `clamp(old / 8, 1 MB, 4 MB)`) and 17-69 full ones.

(The `sweep` and `evac` columns are 2-3x TIME.md 11.6's ratios on the
small heaps: that session's load was 26-42, this one's 54-81, and the
C++ column moves less with load than 80-170 full collections do; the
ratios within this table are like with like.)

### 6.2 Typical collection and longest pause (Mcycles)

Typical = the median collection of a run (the C++: a scavenge; the
combined modes: a minor collection). Longest = the run's longest
collection (the C++: a compaction or, on large 8 and 2 x large 8, a
growth mark-sweep (TIME.md 2); the proved modes: a full collection).

| workload | typical: C++ / msweep / mevac | longest: C++ / evac / **mevac** / msweep | mevac / evac | mevac / C++ |
|---|---|---|---|---|
| large 8 | 0.017 / 0.85 / 0.96 | 28.9 / 81.5 / **56.3** / 37.5 | 0.69 | 1.95 |
| large 32 | 0.093 / 6.4 / 6.0 | 222.9 / 271.6 / **218.8** / 175.9 | 0.81 | 0.98 |
| large 128 | 0.176 / 15.9 / 17.5 | 842.2 / 1062.0 / **835.2** / 686.9 | 0.79 | 0.99 |
| mixed 32 | 0.151 / 1.9 / 2.0 | 195.8 / 192.0 / **49.9** / 67.3 | 0.26 | 0.25 |
| mixed 128 | 0.198 / 6.2 / 6.3 | 716.4 / 682.4 / **283.6** / 269.3 | 0.42 | 0.40 |
| hog 3 | 0.190 / 20.2 / 20.2 | 524.3 / 444.1 / **406.1** / 375.6 | 0.91 | 0.77 |
| 2 x large 8 | 0.018 / 0.94 / 1.02 | 26.5 / 106.0 / **64.0** / 62.4 | 0.60 | 2.42 |
| 4 x mixed 8 | 0.142 / 1.6 / 1.7 | 57.3 / 57.2 / **50.3** / 49.6 | 0.88 | 0.88 |
| 3 x large 32 | 0.101 / 8.5 / 8.8 | 198.9 / 392.1 / **388.5** / 278.4 | 0.99 | 1.95 |

### 6.3 The minor collection's cost, the card scan, and the `places` fix

Per run, the proved minor collections' phases (`logs/minor-phases.txt`,
Mcycles / Minstr):

- **Card scan over swept pages (SWEEP.md gate criterion 3)**: the same
  as over compacted pages. `gather` per run in `minor` / `msweep` /
  `mevac`: large 8 20.5 / 23.2 / 23.1 Mcyc (31.5 / 32.0 / 30.4 Minstr),
  large 128 75.3 / 73.3 / 73.7 (147.1 / 142.7 / 144.7), hog 160.4 / 161.8
  / 162.4 (331.9 / 332.6 / 332.6). The walk over fillers is word by word,
  but only dirty pages are walked and their share is the same; on hog
  (old List backing arrays written every round) the card scan is about a
  quarter of the minor collections' work.
- **`places` was quadratic on sparse pages**: before e89f7746c a minor
  collection of large 8 spent 61 % of its call in `places` (343-348
  Minstr per run), because `do_line` asked `next_marked` for the next
  object of every line and, on a page with few survivors, every empty
  line read the mark words up to the next object (`next_marked` ends at
  the page). `mscan::next_marked_lim` ends the search at the line
  (host feature `mark-scan`; proved, 918 / 925 verified at both widths,
  device code unchanged): `places` per run 343-348 -> 46-47 Minstr on
  large 8, 690-698 -> 497 on large 128, 567-573 -> 237-241 on mixed 128 (all
  minor modes alike). Total GC per run, base -> fix, `msweep`: large 8
  663 -> 363 Minstr, 2 x large 8 1608 -> 1005, mixed 32 870 -> 545,
  large 32 1322 -> 1036, 3 x large 32 5193 -> 4633 (`summary-base.txt`,
  `summary-fix.txt`). It speeds up every proved compaction too.
- What remains of a minor collection on large 8 (msweep, per run): call
  180 Minstr (trace 37, places 46, finish 65, gather 32), plus the glue
  before and after it; per MB of young space about the C++ scavenges'
  instructions (1.6-1.8 M against 1.9 M). The remaining gap of the small
  heaps is the full collections: 19 per run against the C++'s 9, among
  them 15 compactions of a heap under `GEN_MIN_KB` (generations off) and
  3-4 sweeps or compactions of the whole heap at its limit (the large
  ones: 6.8 MB live, 30-50 Mcyc each), where the C++ does 4 growth-phase
  mark-sweeps of up to 6.6 MB.

### 6.4 The answer

**Does the combined mode bring total GC time to the C++ collector's
level (within 1.3x on every workload) while keeping the evacuate
policy's pauses? Not on every workload.** In cycles the combined sweep
mode (`msweep`) is within 1.3x on 7 of 9 workloads (0.23-1.18x; at or
below the C++ on large 32, large 128, mixed, hog and 4 x mixed 8) and
misses on **2 x large 8 (1.71x)** and **3 x large 32 (1.36x)**; the
combined evacuate mode (`mevac`) on 6 of 9, missing on **large 8 (1.33x),
2 x large 8 (1.58x), 3 x large 32 (1.56x)**. In instructions the misses
are 2 x large 8 (1.66x / 1.75x) and, for `mevac`, 3 x large 32 (1.33x).
Against the modes without a minor collection the gap closed from 1.2-23x
to 0.2-1.7x. **The pauses are kept**: `mevac`'s longest collection is at
or below the evacuate policy's on every workload (0.26-0.99x) and at or
below the C++'s longest on six (0.25-0.99x); it is 1.95-2.4x the C++'s on
large 8, 2 x large 8 and 3 x large 32, where the C++'s longest is a
growth-phase mark-sweep or the evacuation's full collection meets a
small C++ old space.

## 7. For the next stage (not done here)

### 7.1 Clauses the combination adds or changes (in force 2026-12-19 to 2026-12-26 as part of T1/T2 and SWEEP.md 6.1 / EVACUATE.md 9.8; not in force since: the code was removed)

Relative to T1/T2 (`trusted-texts-for-approval/README.md` 3.1, 3.2) and
the sweep / evacuation texts (SWEEP.md 6.1/6.2, EVACUATE.md 9.8):

1. **T1, scope**: the case list gains the combined selections
   (`rust-minor-sweep[-all]`, `rust-minor-evacuate[-all]`; CMake
   `TOIT_SANDBOX_RUST_GC_GEN` with `_SWEEP`/`_EVACUATE`), cases U and T as
   for `rust-inplace-minor[-all]`.
2. **T1, E6 `otiled`**, the sentence "When the last collection that ran
   returned, this was a theorem [proved: ... `tiling::lemma_kept_otiled`
   after a full one]" gains: "after a sweeping full collection
   `gsweep::theorem_sw_next_minor`, after an evacuating one
   `gsweep::theorem_ev_next_minor` (the old pages any selection of the
   table's pages that contains every page with a non-zero new top, used
   words the new tops)". E6 (i)'s "no filler word has changed" now also
   covers the sweep's fillers (no new wording needed, but the reviewer
   should know fillers are no longer only the debug shrink's).
3. **T2, the full-collection sentence** ("After a full collection that
   ran, the kept pages are the old pages in table order with their new
   tops ..."): "after a sweep or an evacuation (`toit_gc_collect_sweep`,
   `toit_gc_collect_evacuate`), the pages with a non-zero new top are the
   old pages in table order with their new tops and their cards cleared;
   the page of top 0 that `apply_sweep` kept, if any, is the fresh page
   (its cards cleared); otherwise the window is closed at the last old
   page's top" [model-checked, bounded: see 7.2; reviewed beyond].
4. **SWEEP.md 6.1 scope** ("Not combined with the tail-nursery modes"):
   add "combined with the proved minor collection only in the
   `rust-minor-*` selections, where (S4) changes as in 5."; EVACUATE.md
   9.8 likewise.
5. **SWEEP.md 6.1 (S4)** with generations active (old space at least
   `GEN_MIN_KB`): "The allocation page is the page of top 0 kept by (S3),
   with the top at its start, if there is one; else the window is closed
   at the last page with a non-zero top (the next allocation takes a fresh
   page in `copying_allocate_slow`, T2's fresh-page rule); there is no
   reopenable tail (`rust_tail_chunk_`); T2: the last old page's tail may
   be reopened when the fresh page is not taken." (S5)'s accounting is
   unchanged; the old records are
   the kept pages (T2).
6. The `sw_next_old` description is what the glue must match (3., 5.);
   no clause is added to `entry::derive_minor` (T1's formal part).
7. **SWEEP.md 6.1 and EVACUATE.md 9.8, *Across processes*,** in the
   `rust-minor-*` selections (added 2026-12-16 on `gc/consolidated-fixes`,
   review of `gc/gen-consolidated-3` finding F5): "compacts the heaps it
   reaches" holds for full collections. A target of a collection that does
   not try hard (the first attempt after a failed malloc or a refused
   system allocation) runs a minor collection when generations are active,
   no full collection is owed and it has room for a page
   (`TwoSpaceHeap::collect`). It then keeps its old pages' garbage and
   fillers until its next full collection. "Every full collection of a
   sandboxed heap while the system heap is below the growth mark
   compacts" (SWEEP.md 6.1) holds for full collections only; a trusted
   heap there runs minor collections, and its full collections compact
   only by the rules the bound rule keeps. (Since the bound rule: in
   force since 2026-12-19 by independent review, `review-bound-rule/`.)

### 7.2 The combined variants of the model-checker jobs

Written on branch `mc/combined-handover` (mc-mutants/gen-sweep.sh,
heap-quota-swept.sh; harnesses gen_sweep_glue.cc, gc_rebuild_gen.cc,
heap_quota_swept.cc; the new properties are in the groups `handover`
and `kept`; the mutants are those named below, not one per property):

- `gen-glue-full` with the sweep's page list: `gen-glue-full-sweep`
  (the VM's `apply_sweep` and `rust_gen_after_full` on a sweep's result,
  three pages, every position of a page of top 0, `gen_kept()`, the
  spare page at the end of the list): LP64 0/734, ILP32 0/734; ten mutants
  killed at both widths (20/20).
- `gc-rebuild-sweep*`, `gc-rebuild-evac*` with generations on:
  `gc-rebuild-gen-sweep` (one page; LP64, ILP32), `-sweep-two` (two
  pages; ILP32), `-evac` and `-evac-target` (one page, without and with a
  target page; ILP32), a minor collection stubbed to fall back,
  with gc_rebuild.cc's groups and `handover` (the closed window checked,
  then (S4)'s other clauses): slow tier,
  0 properties failed in each (2004 to 2178 properties; 439 s to 2190 s). The
  extraction sends the statistics counter `rust_gen_full_why_[gen_why]` to
  an array beside the heap object (a write at a symbolic index into the
  object made the formula too large for 24 GB).
- `gen-glue-skipped` with the sweep policy: the `handover` property "a
  skipped full collection changes no generational state" in
  `gc-rebuild-gen-*` (the VM's `rust_sweep_decide` before it; mutant
  `gc-rebuild-gen-sweep-skip-pays`): slow tier.
- `gen-glue-fresh` after a sweep: the closed window and the young page
  in `gen-glue-full-sweep` (mutants `-open`, `-young`) and
  `gc-rebuild-gen-*`.
- `heap-quota-rust-*` in the combined mode: `heap-quota-rust-comb-grow`
  0/663 and `-comb-step` 0/544 at LP64, ILP32, ILP32-4k (H-GC-R's
  evacuation variant: a minor collection keeps a subset, the
  `kept <= N` disjunct); mutants `-comb-no-reopen`, `-comb-trusted-limit`
  killed at all three.
- The counter-access configuration with both options: `host-rgc-all`
  (since dd550ea0b): `verified/check.sh --only counter-access` passes
  (88 accesses in round 4a, all listed).
- Added: "nothing is allocated below a kept top" from a sweep's state:
  `heap-quota-swept-grow` and `heap-quota-swept-comb-grow`
  (docs/sandbox-guarantee.md 2.8).

### 7.3 What remains of this stage's question

- Total GC on the small heaps run in several processes (2 x large 8:
  1.6-1.7x; 3 x large 32: 1.4-1.6x) and the combined evacuate mode on
  large 8 (1.33x) is above the 1.3x criterion. Section 6.3 places the
  rest in the full collections, not in the minor collection: 15 of 19
  full collections per large-8 heap happen while its old space is under
  `TOIT_SANDBOX_GC_GEN_MIN_KB` (1 MB: generations off, every collection a
  compaction of a growing heap), and 3-4 at the heap's limit collect the
  whole heap where the C++ does growth-phase mark-sweeps. Candidates
  [estimate, not measured]: generations from a smaller old space (the
  knob exists), and the heap-limit rule after a minor collection (the
  C++ grows its old space by promotion without a full collection until a
  promotion fails). Both are policy; neither changes a proof. (Measured
  and decided in section 8: generations from size 0; the heap-limit rule
  is the C++'s and stays.)
- Of a minor collection after the `places` fix (large 8): `finish` (the
  fused slide and update over the young pages) 65 Minstr per run, the
  largest phase; `trace` 37, `gather` 32, `places` 46.
- `cli/large-array-chain-snapshot` is slow in verify mode in the modes with
  the minor collection. Measured in `rust-minor-sweep-all` and
  `rust-minor-evacuate-all`: 217 to 333 s in the sandbox ctests of
  2026-12-23; 597 and 528 s on a machine at load 100, where the same modes
  took 13 and 20 s without verify mode. Each minor collection's checks walk
  the whole old space, and the number of minor collections grows with the
  chain, so the time grows roughly with the square of its length. The test
  passes in these runs: not a correctness failure. Its limit, 120 s before,
  is 1800 s in builds with the proved collector or the C++ prototypes
  (tests/sandbox/CMakeLists.txt). Its program now starts the untrusted
  container with `run-time-ms` 0: on an overloaded machine in verify mode
  the policy's 2 s run-time limit had ended it (exit code 241). So the test
  says nothing about that limit (the `quota-run-time*` tests do).
- The mutants of section 1 must be re-run and re-recorded by the owner.
- Cycles were measured at load 54-81; a quiet machine would firm up the
  cycle ratios (the instruction ratios agree in sign everywhere but
  large 32, where `msweep` / `mevac` are 0.70 / 0.76x in instructions and
  1.01 / 0.98x in cycles).
- Policy: section 8 (the small heaps, the knobs, the chosen defaults).

## 8. The policy of the combined modes (branch `gc/gen-sweep-policy`)

Policy and measurement only: no proof, no trusted text, no function a
model-checker job extracts is changed (8.7). Scripts, logs, the small
workloads: `opentoit-sandbox-artifacts/gc-gen-sweep/policy/`.

### 8.0 Short version

- **The gap was larger than section 6 knew** [measured]: the benchmark set
  had no small heap. On programs of 7 KB-1 MB live the combined modes with
  the policy of section 2.4 spent **20-75x the C++ collector's GC
  instructions on the allocation-heavy ones** (alloc 100 KB 34x, 3 x 200 KB
  75x, 800 KB 20x) and 0.8-2.7x on the others. Cause: while the old space
  is under `GEN_MIN_KB` (1 MB) generations are off, and a trusted heap's
  growth target (`TRUSTED_GROWTH_PCT` 25: a collection every max(2, kept /
  4) pages) makes every collection a full compaction of the whole heap: on
  alloc 100, 955 compactions per run against the C++'s 2627 scavenges and
  3 old-space collections. The same mechanism is section 6.3's "15 of 19
  full collections" of large 8 (14 compactions, 57 of 362 Minstr).
- **Chosen** (8.3): in the combined modes generations at every size
  (`GEN_MIN_KB` 0), sweeps at every size (`SWEEP_MIN_KB` 0), evacuation at
  the sweep's waste divisor (`EVAC_DIV` 8); the young space unchanged.
  Every reviewed rule unchanged (try-hard compacts, a heap collected for
  another process compacts, bounds and quota compact (a trusted heap's
  without the growth mark since the bound rule, SWEEP.md 6.1),
  `rust_evac_room`'s
  quota and floor margin); the refusal paths refuse at the compacting
  collector's step exactly (8.5).
- **Result** (instructions; 8.6): large 8 1.20 -> 1.05x (`msweep`), 1.26
  -> 1.07x (`mevac`); 3 x large 32 1.20 / 1.32 -> 1.13x; 2 x large 8 1.66 /
  1.83 -> 1.41 / 1.43x; small heaps 0.8-75x -> 0.4-9.7x. In cycles (load
  16-20): large 8 0.81x, 3 x large 32 0.81x, 2 x large 8 1.00-1.03x.
  **Still missed**: 2 x large 8 in instructions, the allocation-heavy small
  heaps (alloc 100 5.5x, 3 x alloc 200 4.5-7.2x, alloc 800 1.3-1.4x
  cycles), service in `msweep` (1.46x). `mevac`'s longest pause against the
  C++'s: large 8 1.70 -> 1.20x, 2 x large 8 2.20 -> 2.04x, 3 x large 32
  1.36 -> 0.84x (cycles).
- **Memory** (8.4): the proved minor modes hold more pages than the C++
  collector on most workloads with either policy (large 8 +41-58 %, large
  32 +24-31 %). The new policy doubles the small heaps' peak (alloc 100 6
  -> 16 pages against the C++'s 8; sandboxed 7 KB heaps 9 -> 22-29 against
  11-12): the price of sweeping small heaps. `SWEEP_MIN_KB=1024` keeps them
  at the C++'s level for 2-3.5x their GC time (8.2 (b)).
- **What remains is not policy** (8.8): (1) promotion by whole pages: a
  minor collection keeps at least one 32 KB page for its survivors, so a
  small heap's old space grows by a page per minor collection (16 pages per
  MB allocated on alloc 100, against the C++'s 3 KB promoted per MB) and
  reaches the doubled limit every few minor collections; (2) the minor
  collection's fixed cost, about 100 Kinstr (a scavenge: 14-16 Kinstr);
  (3) the trace's page lookup on non-contiguous page sets: a sweep of the
  same live set costs 2.4x the trace instructions in two processes
  (LOOKUP.md 7), and 331 vs 443 Minstr at the same 110 MB on two page
  layouts of one process.

### 8.1 The gap, by collection kind and trigger [measured]

Measurement glue (`scripts/policy-glue.pl`, never committed): a `GENF` line
per full collection of a heap with the minor modes (why: generations
`off`, the heap's `limit`, ...; kind: sweep, compact, evac;
`rust_sweep_decide`'s reason; pages; live). `scripts/pbreak.awk` sums per
kind (the C++: `CPH` mark-sweep / compaction). Per run, Minstr (Mcyc), the
old policy = the defaults at 92a352e5f (`logs/F/break-ACD.txt`, load
16-20):

| workload | C++: scavenges / mark-sweeps / compactions | combined, old policy: minor / full by kind |
|---|---|---|
| large 8 | 4010: 225 (105) / 8: 78 (32) / 1: 0.1 | `msweep` 111: 218 (74) / off-compact-small 14: 57 (16), off-sweep 2: 9, limit-sweep 2: 50 (29), limit-compact-waste 1: 29 (10); `mevac` limit-evacuate 2: 76 (35) |
| 2 x large 8 | 8018: 448 (208) / 16: 152 (60) | `msweep` 221: 520 (165) / off-compact 27: 162 (46), limit-sweep 4.4: 210 (70), waste-compact 1.6: 78 (21) |
| 3 x large 32 | 15343: 2375 (980) / 27: 496 (177) / 4: 973 (305) | `msweep` 150: 2576 (709) / off-compact 34: 116, limit-sweep 12: 1751 (548), waste-compact 3: 129; `mevac` limit-evacuate 9: 1602 (496) |
| alloc 100 KB | 2627: 36 / 2: 1 | 955 off-compact-small: 1268 (354) |
| 3 x alloc 200 KB | 5294: 83 / 9: 8 | 2008 off-compact-small: 6785 (1712) |

- The C++ collector's old space grows by doubling from 32 KB (large 8's
  mark-sweeps at 30 K, 92 K, 228 K, 489 K, 1 M, 2 M, 4.1 M, 6.9 M used).
  The old policy's 14-34 full collections per heap below 1 MB are the
  trusted growth target with generations off; above 1 MB the full
  collections follow the same doubling (`ObjectHeap::update_pending_limit`,
  the same function for both collectors).
- The limit sweeps cost what the C++ mark-sweeps cost in one process
  (large 8: 4 + 8 + 17 + 34 = 64 Minstr against 5 + 11 + 22 + 37 = 74),
  **twice as much per live byte in two processes**: the 136-page sweep of
  large 8 has a trace of 11.4 Minstr alone and 27.7 Minstr in 2 x large 8,
  the same live set (`RSX` lines). That is the page lookup on interleaved
  pages (LOOKUP.md 0: "several interleaved heaps +23-35 %"), not policy.
- The minor collection per collected byte (`scripts/perbyte.awk`,
  `logs/F/perbyte.txt`): at or below a scavenge on every large heap (large
  8 1.94 vs 1.86 instructions per byte, large 32 4.4 vs 5.7, large 128 8.9
  vs 15.9, hog 5.3 vs 27.4; cycles 0.25-0.8x); 1.2x in several processes
  (2 x large 8 2.26 vs 1.86, 3 x large 32 7.1 vs 6.0: the lookup again);
  2.3-3.4x on the tiny heaps (alloc 100: 1.50 vs 0.44), where a minor
  collection of a 64 KB young space costs about 110 Kinstr
  (`logs/one-alloc200-g0s0.log`: glue 45 K, card scan 28 K, `places` 18 K,
  finish 13 K, trace 6 K) against a scavenge's 14-16 K. So the minor
  collection, which compacts in place, is not the large heaps' problem;
  a scavenge copies, and the data show no per-byte penalty of the
  in-place compaction there.

### 8.2 The knobs' curves [measured]

Each cell: total GC Minstr / longest collection Minstr / peak pages,
median of 2-3 runs (instruction counts are exact and repeat to the
instruction; cycles in the logs). Workloads: the small set
(`progs/small-load.toit`: alloc KB ROUNDS, steady, service, P processes),
`trusted-load.toit` / `multi-load.toit` as in section 6, `gcload.toit`
(sandboxed containers, no quota).

**(a) `GEN_MIN_KB`** (KB of old-space used words; `msweep` with
`SWEEP_MIN_KB` 0; `logs/b2`, `logs/curve-a.md`):

| workload | C++ | 1024 | 256 | 64 | 0 |
|---|---|---|---|---|---|
| alloc 100 | 37 / 1 / 8 | 986 / 1 / 8 | 986 / 1 / 8 | 338 / 1 / 16 | 338 / 1 / 16 |
| alloc 800 | 71 / 4 / 47 | 1437 / 10 / 41 | 109 / 4 / 76 | 111 / 5 / 76 | 112 / 5 / 76 |
| steady 800 | 49 / 8 / 65 | 115 / 8 / 76 | 65 / 8 / 118 | 55 / 4 / 141 | 55 / 4 / 141 |
| service 400 x 2 | 80 / 9 / 69 | 192 / 16 / 78 | 123 / 16 / 84 | 119 / 17 / 88 | 120 / 17 / 90 |
| 3 x alloc 200 | 90 / 1 / 36 | 5183 / 4 / 33 | 4883 / 4 / 54 | 648 / 4 / 82 | 596 / 4 / 92 |
| large 8 | 303 / 36 / 272 | 329 / 31 / 406 | 320 / 32 / 447 | 308 / 32 / 383 | 319 / 42 / 383 |
| 2 x large 8 | 604 / 36 / 544 | 894 / 67 / 856 | 847 / 70 / 905 | 851 / 69 / 766 | 851 / 69 / 766 |
| 3 x large 32 | 3844 / 324 / 3072 | 4288 / 293 / 3900 | 4552 / 310 / 3837 | 4334 / 301 / 3774 | 4336 / 301 / 3774 |

A heap whose old space stays under the minimum keeps the old behaviour
(256 on alloc 100 and 3 x alloc 200). **No floor**: with the costs of 8.1
(a minor collection about 100 Kinstr plus 1-1.5 instructions per young
byte; a compaction about 12.5 instructions per live byte, 2.6 Minstr at
208 KB) a compaction of the whole heap is cheaper only below about 10 KB
live, and the heaps that small (the sandboxed ones) never reach their
young space before their limit, so no minor collection runs in them
anyway. At every size measured (7 KB to 110 MB live) generations on were
cheaper or equal. The rule is "always" (0).

**(b) `SWEEP_MIN_KB`** (KB of the heap's pages; `GEN_MIN_KB` 0; `logs/b3`;
the 1024 column and the sandboxed rows `logs/H` and `logs/F`):

| workload | C++ | 0 | 128 | 256 | 1024 |
|---|---|---|---|---|---|
| alloc 100 | 38 / 1 / 8 | 338 / 1 / 16 | 328 / 1 / 16 | 340 / 1 / 16 | 742 / 1 / 8 |
| alloc 800 | 71 / 4 / 47 | 112 / 5 / 76 | 112 / 5 / 76 | 110 / 4 / 78 | 122 / 8 / 76 |
| steady 800 | 49 / 8 / 65 | 55 / 4 / 141 | 65 / 8 / 114 | 53 / 3 / 143 | 71 / 8 / 116 |
| service 400 x 2 | 94 / 9 / 67 | 121 / 17 / 92 | 141 / 17 / 82 | 154 / 16 / 78 | 163 / 17 / 77 |
| 3 x alloc 200 | 90 / 1 / 36 | 620 / 4 / 86 | 515 / 4 / 110 | 565 / 4 / 90 | 1966 / 4 / 42 |
| gcload strings | 38 / 0.1 / 11 | 24 / 0.3 / 26 | - | - | 43 / 0.2 / 10 |
| gcload worker | 37 / 0.2 / 12 | 16 / 0.4 / 28 | - | - | 38 / 0.3 / 9 |
| large 8 | 303 / 36 / 272 | 319 / 42 / 383 | 321 / 42 / 383 | 286 / 34 / 460 | 312 / 35 / 447 |
| 2 x large 8 | 604 / 36 / 544 | 844 / 69 / 766 | 860 / 69 / 766 | 766 / 66 / 920 | 822 / 65 / 898 |
| 3 x large 32 | 3844 / 324 / 3072 | 4342 / 301 / 3774 | 4360 / 301 / 3774 | 4341 / 301 / 3774 | 4078 / 276 / 3909 |

"Is 'below `SWEEP_MIN_KB` compact' still right now that minor collections
exist?" has two answers. **For GC time, no**: with minor collections a
small heap's full collections are the limit's, and sweeping them cuts the
tiny heaps' GC instructions by half to two thirds (alloc 100 742 -> 338,
3 x alloc 200 1966 -> 620, the sandboxed heaps 43 -> 24 and 38 -> 16).
**For memory, yes**: a sweep keeps every page that holds a survivor and
the doubled limit is then taken of those pages, so alloc 100 and the 7 KB
sandboxed heaps double their peak (8 -> 16, 10 -> 26 pages). SWEEP.md 1.3's
reason (half of a small heap's partly live page is dead after a
collection) is a memory reason and still holds. The default (0) takes the
time; the knob gives the memory back (8.3). The large heaps' differences
between 0 and 256 are where the doubling sequence lands (below).

**(c) The young space** (`GEN_MIN_KB` 0, `SWEEP_MIN_KB` 0; `logs/b3`,
`logs/curve-c.md`): the divisor (8 = default; 4, 16), the minimum (256 KB
instead of 1 MB), and the trusted growth target (which bounds a trusted
heap's young space to max(2, old / 4) pages under 4 MB of old space) at
50 and 100 %:

| workload | default | div 4 | div 16 | min 256 KB | growth 50 % | growth 100 % |
|---|---|---|---|---|---|---|
| alloc 800 | 112 / 5 / 76 | 112 / 5 / 76 | 112 / 5 / 76 | 128 / 5 / 84 | 105 / 10 / 78 | 275 / 10 / 72 |
| steady 800 | 55 / 4 / 141 | 55 / 4 / 141 | 55 / 4 / 141 | 93 / 8 / 178 | 65 / 8 / 92 | 74 / 8 / 80 |
| 3 x alloc 200 | 620 / 4 / 86 | 651 / 4 / 82 | 627 / 4 / 80 | 644 / 4 / 85 | 548 / 4 / 72 | 1010 / 4 / 66 |
| large 8 | 319 / 42 / 383 | 292 / 41 / 383 | 319 / 43 / 383 | 321 / 43 / 383 | 323 / 38 / 402 | 350 / 44 / 391 |
| 2 x large 8 | 844 / 69 / 766 | 809 / 69 / 766 | 852 / 69 / 766 | 840 / 69 / 766 | 873 / 67 / 804 | 978 / 72 / 778 |
| 3 x large 32 | 4342 / 301 / 3774 | 4258 / 302 / 3894 | 4495 / 302 / 3508 | 4260 / 301 / 3795 | 4630 / 298 / 3792 | 5064 / 307 / 3609 |

Within +-5 % except divisor 4 on large 8 / 2 x large 8 (-9 / -4 %, the
typical minor pause 2.3x) and a 100 % growth target (worse). On the small
heaps the young space hardly matters: the room under the doubled limit is
about the live size, so the limit ends the young space before its rule
does. A smaller minimum for the sandboxed heaps (young space 1 MB, limit
reached first: no minor collection runs in them) at 128 and 256 KB
(`logs/F`, `mevac:ym128`, `mevac:ym256`): more minor collections and more
instructions (strings 21 -> 38-63 Minstr), no memory gain. **Unchanged**;
the knobs `TOIT_SANDBOX_GC_YOUNG_DIV`, `_YOUNG_MIN_KB`, `_YOUNG_MAX_KB`
(KB of young pages) are new (f5ef356ff), defaults 8, 1024, 4096.

**(d) The evacuation trigger** (`mevac`, `GEN_MIN_KB` 0, `SWEEP_MIN_KB` 0;
`logs/b3`, `logs/r2`, `logs/G`, `logs/curve-d.md`): `EVAC_DIV` 8 / 16 / 32
(the evacuate modes' default) / 64:

| workload | 8 | 16 | 32 | 64 |
|---|---|---|---|---|
| alloc 800 | 107 / 4 / 78 | 154 / 6 / 77 | 165 / 6 / 71 | 165 / 6 / 71 |
| steady 800 | 65 / 5 / 110 | 75 / 8 / 110 | 79 / 5 / 114 | 79 / 5 / 114 |
| large 8 | 323 / 44 / 415 | 368 / 67 / 385 | 375 / 63 / 362 | 375 / 63 / 362 |
| 2 x large 8 | 864 / 70 / 830 | 991 / 106 / 776 | 1009 / 103 / 724 | 1006 / 103 / 724 |
| 3 x large 32 | 4342 / 301 / 3774 | 4628 / 432 / 3786 | 4609 / 409 / 3801 | 4787 / 401 / 3735 |
| mixed 32 | 527 / 61 / 880 | 632 / 91 / 831 | 680 / 90 / 797 | 730 / 140 / 829 |
| mixed 128 | 1928 / 255 / 2846 | 1929 / 236 / 2818 | 1933 / 236 / 2818 | 2106 / 346 / 2770 |
| 4 x mixed 8 | 1574 / 43 / 1539 | 1720 / 62 / 1280 | 1622 / 52 / 1326 | - |

Large 8's longest pause with 32 is an evacuation at the heap's limit in
the growth phase (6.9 MB live: 63 Minstr against a sweep's 35): with minor
collections the waste a growth-phase sweep leaves (the partly live young
pages) is above 1/32 of the kept pages at every doubling, so every limit
collection evacuated. With 8 an evacuation runs exactly where the sweep
mode would compact (the waste rule's divisor) and none in the growth
phase: total and longest at the sweep mode's on every workload. Its cost:
fewer evacuations keep fewer pages dense (4 x mixed 8: peak 1539 against
1280-1326 pages with 16-32).

**The doubling lottery.** The large heaps' longest pause and peak depend
on where the doubling sequence of the limit collections lands and on the
page layout, which every change early in a run shifts: large 128's last
sweep (110 MB live, the same live set every time) cost 608 / 608 / 425 /
352 / 497 / 496 Minstr with `GEN_MIN_KB` 0 / 64 / 128 / 256 / 512 / 1024
(`logs/r2`, `logs/r1`) and its trace alone 443 vs 331 Minstr between 0
and 1024 (`RSX`): not monotonic in the knob, deterministic per
configuration (repeated runs give identical instruction counts), caused by
the page lookup's cost on the layout (LOOKUP.md 7), not by the policy's
choice of collection.

### 8.3 The chosen policy (defaults, hosts; d900d6b3e)

In the combined modes (`TOIT_SANDBOX_GC=rust-minor-sweep[-all]`,
`rust-minor-evacuate[-all]`: `sandbox_rust_combined_selected`) only; the
sweep, evacuate and minor modes keep their defaults:

| knob | unit | combined modes | elsewhere |
|---|---|---|---|
| `TOIT_SANDBOX_GC_GEN_MIN_KB` | KB of the old pages' used words (fillers included) | **0** (generations always) | 1024 |
| `TOIT_SANDBOX_GC_SWEEP_MIN_KB` | KB of the heap's pages (`Space::size`) | **0** (sweeps at every size) | 1024 |
| `TOIT_SANDBOX_GC_EVAC_DIV` | divisor D of the kept pages' bytes: evacuate when the waste is at least max(1 page, kept / D) | **8** (the sweep's waste divisor) | 32 |
| `TOIT_SANDBOX_GC_YOUNG_DIV`, `_YOUNG_MIN_KB`, `_YOUNG_MAX_KB` | divisor; KB of young pages | 8, 1024, 4096 (unchanged) | same |
| `TOIT_SANDBOX_GC_SWEEP_WASTE_DIV`, `_TRUSTED_GROWTH_PCT` | divisor; percent of the kept pages | 8, 25 (unchanged) | same |

The heap's limit is unchanged (twice the heap's pages and external memory
after a full collection, `ObjectHeap::update_pending_limit`, the C++
collector's function too): with generations from size 0 the limit
collections follow the C++'s doubling (large 8: 10 full collections
against its 9), so no growth-factor change is needed; a larger factor
would only trade memory, of which the minor modes already hold more
(8.4). Every rule the reviews require stands in `rust_sweep_decide`,
unchanged text: try-hard compacts (F4), a heap collected for another
process compacts, a bound or the quota compacts, `rust_evac_room` keeps
the quota and the floor margin (B4-B6). Since the bound rule (SWEEP.md
6.1) the system below the growth mark is no bound for a trusted heap
(the system process's heap only when the waste rule counts its tails:
`TOIT_SANDBOX_GC_WASTE_TAILS` 1 or 2 with generations active for it);
without a floor (these measurements) no decision changes (DEVICE-GEN.md
section 64). To prefer memory over GC time on
small heaps: `TOIT_SANDBOX_GC_SWEEP_MIN_KB=1024` (8.2 (b), 8.4).

### 8.4 Memory: peak pages against the C++ collector [measured]

Peak pages = the most pages a heap held (GCSTATS `peak_pages`, summed over
the workload's heaps: old and young pages, the spare page, the
evacuation's target pages once added, the sweep's waste inside its pages;
the C++: both spaces and the scavenge's to-space page). `logs/F`, the last
column `logs/H`; **!** = more than +15 %:

| workload | C++ | msweep | mevac | msweep, old | mevac, old | new, SWEEP_MIN 1024 |
|---|---|---|---|---|---|---|
| alloc 100 | 8 | 16 (2.00 !) | 18 (2.25 !) | 6 (0.75) | 6 (0.75) | 8 (1.00) |
| alloc 800 | 47 | 76 (1.62 !) | 78 (1.66 !) | 41 (0.87) | 42 (0.89) | 76 (1.62 !) |
| steady 800 | 65 | 141 (2.17 !) | 110 (1.69 !) | 127 (1.95 !) | 49 (0.75) | 116-145 (1.8-2.2 !) |
| service 400 x 2 | 69 | 90 (1.30 !) | 91 (1.32 !) | 79 (1.14) | 89 (1.29 !) | 77-98 (1.1-1.4 !) |
| 3 x alloc 200 | 36 | 106 (2.94 !) | 70 (1.94 !) | 27 (0.75) | 27 (0.75) | 42 (1.17 !) |
| gcload strings | 11 | 26 (2.36 !) | 22 (2.00 !) | 9 (0.82) | 9 (0.82) | 10 (0.91) |
| gcload worker | 12 | 28 (2.33 !) | 29 (2.42 !) | 9 (0.75) | 9 (0.75) | 9 (0.75) |
| large 8 | 272 | 383 (1.41 !) | 415 (1.53 !) | 429 (1.58 !) | 421 (1.55 !) | 447 (1.64 !) |
| 2 x large 8 | 544 | 766 (1.41 !) | 830 (1.53 !) | 860 (1.58 !) | 845 (1.55 !) | 898 (1.65 !) |
| 3 x large 32 | 3072 | 3774 (1.23 !) | 3774 (1.23 !) | 3537 (1.15) | 3649 (1.19 !) | 3909 (1.27 !) |
| 4 x mixed 8 | 1316 | 1540 (1.17 !) | 1536 (1.17 !) | 1484 (1.13) | 1256 (0.95) | 1434 (1.09) |
| large 32 | 1064 | 1398 (1.31 !) | 1398 (1.31 !) | 1318 (1.24 !) | 1349 (1.27 !) | 1443 (1.36 !) |
| large 128 | 4096 | 4198 (1.02) | 4198 (1.02) | 4223 (1.03) | 4438 (1.08) | 4200 (1.03) |
| mixed 32 | 1247 | 880 (0.71) | 880 (0.71) | 879 (0.70) | 851 (0.68) | 863 (0.69) |
| mixed 128 | 4048 | 2846 (0.70) | 2846 (0.70) | 2850 (0.70) | 2800 (0.69) | - |
| hog 3 | 8177 | 8192 (1.00) | 8192 (1.00) | 8448 (1.03) | 8448 (1.03) | - |

Why the proved minor modes hold more: (1) the doubled limit after a full
collection is taken of the pages kept, and a sweep keeps partly live pages
and never allocates into their holes (no free lists), where the C++'s
mark-sweep reuses its free memory for promotion; (2) promotion keeps whole
young pages (8.8). The large heaps' +23-58 % is there with either policy
(where the last doubling lands decides it: 383-447 pages on large 8). The
new policy adds the small heaps' doubling (sweeps, 8.2 (b)).

### 8.5 Tests [tested]

At d900d6b3e, `build/host-all` (all four CMake options), verify mode
(`TOIT_SANDBOX_GC_VERIFY=1`), the default policy (no knob set):

- Sandbox ctests (`scripts/ctests.sh`): `rust-minor-sweep-all` **212/212**,
  `rust-minor-evacuate-all` **212/212** (`logs/ctest-pol-*.log`; section
  5.1's `large-array-chain-snapshot` timeout did not occur).
- `tests/sandbox/rust-gc/*` are part of those runs; the sweep and evacuate
  refusal tests (they select `rust-sweep` / `rust-evacuate`, whose policy
  is unchanged) pass. The same refusal scenarios in the combined modes
  (`progs/refusal-combined-check.toit`, measurement only: a 3 MB quota,
  object / external / stack / receive paths, fits at 90 % of the
  compacting collector's step M, refused after a try-hard compaction):
  the new policy refused at **exactly M** on every path in both modes
  (2026, 51, 6, 992 steps); the old policy at M, M, M, M - 1
  (`logs/refusal-combined.log`). No quota behaviour moved.
- The whole host ctest suite (`verified/check.sh`'s `rust-gc-all`
  command: `-LE flaky`, without `udp-reuse-port-test`) in
  `rust-minor-evacuate-all`, verify mode: **1316/1316**
  (`logs/rust-gc-all-mevac.log`: 1232 passed and 84 failed or not run for
  want of test assets the first build lacked: the `toitp` snapshots, the C++
  ctests, the vessels; after `ninja build_test_assets` the 84 passed,
  `logs/rust-gc-all-mevac-rerun.log`). In `rust-minor-sweep-all`:
  **1316/1316** (`logs/rust-gc-all-msweep.log`, 174 s).
- `verified/cxx/annotated/render.sh --check`: 86 ok (no sidecar drift).

### 8.6 Against the criterion [measured]

`logs/F/ratios.txt`: medians of 3 runs (5 on large 8 and 2 x large 8),
load 16-20 (lower than section 6's 54-81: the cycle ratios of the large
heaps are lower here for both policies; compare within the table). Total
GC and the longest collection against the C++ collector, cycles /
instructions:

| workload | msweep total | mevac total | mevac longest | old: msweep, mevac total | old: mevac longest |
|---|---|---|---|---|---|
| large 8 | 0.81 / 1.05 | 0.81 / 1.07 | 1.20 / 1.21 | 0.99 / 1.20, 0.96 / 1.26 | 1.70 / 1.30 |
| 2 x large 8 | 1.00 / 1.41 | 1.03 / 1.43 | 2.04 / 1.91 | 1.13 / 1.66, 1.27 / 1.83 | 2.20 / 2.72 |
| 3 x large 32 | 0.82 / 1.13 | 0.81 / 1.13 | 0.84 / 0.93 | 0.87 / 1.20, 0.99 / 1.32 | 1.36 / 1.40 |
| 4 x mixed 8 | 0.19 / 0.24 | 0.18 / 0.24 | 0.59 / 0.77 | 0.17 / 0.26, 0.20 / 0.30 | 0.68 / 1.14 |
| large 32 | 0.58 / 0.68 | 0.55 / 0.68 | 0.53 / 0.43 | 0.54 / 0.70, 0.65 / 0.76 | 0.90 / 0.58 |
| large 128 | 0.49 / 0.55 | 0.50 / 0.55 | 0.64 / 0.47 | 0.50 / 0.53, 0.59 / 0.60 | 0.89 / 0.58 |
| mixed 32 | 0.18 / 0.23 | 0.18 / 0.23 | 0.35 / 0.27 | 0.19 / 0.24, 0.19 / 0.25 | 0.32 / 0.27 |
| mixed 128 | 0.27 / 0.31 | 0.28 / 0.31 | 0.30 / 0.29 | 0.27 / 0.31, 0.28 / 0.34 | 0.43 / 0.44 |
| hog 3 | 0.35 / 0.22 | 0.34 / 0.23 | 0.83 / 0.42 | 0.33 / 0.23, 0.33 / 0.22 | 0.80 / 0.46 |
| alloc 100 | 5.56 / 9.00 | 5.48 / 9.21 | 1.33 / 1.29 | 14.2 / 33.9 (both) | 2.00 / 1.86 |
| alloc 800 | 1.29 / 1.57 | 1.40 / 1.51 | 1.71 / 0.86 | 12.4 / 20.1, 16.3 / 25.9 | 2.12 / 2.35 |
| steady 800 | 0.86 / 1.12 | 1.06 / 1.34 | 1.07 / 0.67 | 1.26 / 1.88, 7.11 / 12.5 | 0.74 / 0.88 |
| service 400 x 2 | 1.46 / 1.50 | 1.22 / 1.24 | 1.68 / 1.10 | 2.00 / 2.57, 2.33 / 2.71 | 2.03 / 1.55 |
| 3 x alloc 200 | 4.47 / 6.14 | 7.24 / 9.66 | 3.00 / 2.27 | 34.2 / 75.2 (both) | 3.20 / 3.09 |
| gcload strings | 0.57 / 0.62 | 0.65 / 0.56 | 2.00 / 2.00 | 0.82 / 1.12 (both) | 1.00 / 2.00 |
| gcload worker | 0.45 / 0.43 | 0.50 / 0.40 | 1.50 / 1.50 | 0.65 / 0.77 (both) | 1.00 / 1.50 |

(The small heaps' longest collections are 0.1-4 Mcyc: ratios of tiny
numbers.) Typical collection (the median): a proved minor collection takes
0.3-8 Mcyc on the large heaps against a scavenge's 0.01-0.15, 0.05-0.2 on
the small ones against 0.007-0.03; the minor collections are 30-120x
rarer.

**Plainly**: total GC within 1.3x of the C++ collector in cycles on every
large-heap workload in both modes (0.18-1.03x), and in instructions on all
of them but 2 x large 8 (1.41-1.43x: the page lookup on two processes'
interleaved pages, 8.1). On the small heaps: met by the sandboxed ones
(0.4-0.65x), steady (0.86-1.06x cycles; 1.12-1.34x instructions) and
service in `mevac` (1.22-1.24x); **missed** by the allocation-heavy small
heaps (alloc 100 5.5x, 3 x alloc 200 4.5-7.2x, alloc 800 1.3-1.4x cycles)
and service in `msweep` (1.46x). The evacuate policy's pauses: `mevac`'s
longest is at or below the old policy's on every large workload and
0.59-2.04x the C++'s (above it on large 8, 1.20x, and 2 x large 8, 2.04x,
the latter a two-process sweep). Memory: 8.4, flagged on 12 of 16
workloads (8 of them also with the old policy).

Regression check on the large set (new against old, same mode,
instructions; `logs/F`): every total lower or within 3 % but large 128
`msweep` (+3.2 %); longest pause: `msweep` large 128 +22 %, large 32 +11 %
(the doubling lottery of 8.2), `mevac` lower everywhere but mixed 32
(+3.4 %); peak pages: large 32 +3.6-6 %, mixed 32 `mevac` +3.4 %, 4 x
mixed 8 `mevac` +22 % (8.2 (d)). These exceed the 3 % rule: the first
group is the page-layout effect on the trace, the last the evacuation
divisor's trade (`EVAC_DIV=16` or 32 gives that memory back for 6-10 %
more instructions and a longer longest pause on mixed 32 and 3 x large 32).

### 8.7 Model-checker jobs

**None affected.** `scripts/extracted.sh` prints every function of
`src/sandbox_gc.cc` that `run.sh` (`heap_quota_inc`),
`mc-mutants/gc-rebuild.sh` and `mc-mutants/gen.sh` extract
(`TwoSpaceHeap::collect`, `rust_sweep_decide`, `copying_allocate_slow`,
`rust_gc_adjust_limit`, `apply_sweep`, `rust_evac_room`, `add_targets`,
the `rust_gen_*` glue): identical at 92a352e5f and d900d6b3e (1438
lines). The defaults live in `rust_sweep_min_bytes` and `rust_evac_div`
(stubbed with any value by `harness/gc_rebuild.cc`),
`rust_gen_min_old_bytes` (stubbed by `harness/gen_glue.cc`) and
`rust_gen_young_pages` (extracted by none); the mutant hashes cover only
the harness directory. No job family needs a re-run for this branch; the
`gc-rebuild` family was therefore not run.

### 8.8 What remains (proof side and glue, not policy)

1. **Promotion by whole pages on small heaps.** Every minor collection
   keeps at least one young page for its survivors and closes it (T2's
   fresh-page rule): alloc 100 keeps 16 pages per MB allocated for 20 KB
   of survivors (`logs/F/perbyte.txt`, pages/MB); the old space reaches the
   doubled limit after about live / 32 KB minor collections, and the full
   collections there are 30-75 % of the small heaps' GC. GENERATIONAL.md's
   design table assumed a 1 MB young space ("under 3 % with a 1 MB young
   space"); a small trusted heap's young space is 2 pages and the loss up
   to 50 %. Candidates: the next young space starting in the last kept
   young page's tail (a mid-page young boundary: `collect_ip` over part of
   a page, T1/T2 changes), or promotion into the last old page's tail.
2. **The minor collection's fixed cost**, about 100 Kinstr on a 64 KB
   young space (glue 45 K: tables, two root walks, the finalizer nodes;
   card scan 28 K; `places` 18 K over two pages), a scavenge 14-16 K.
3. **The page lookup on non-contiguous page sets** (LOOKUP.md 7): 2 x
   large 8's sweeps cost 2.4x the trace instructions per live byte of one
   process's, and one process's page layout moves a 110 MB sweep by a
   third (8.2). An O(1) page index (as the C++'s `GcMetadata`) would bring
   2 x large 8 under 1.3x in instructions by this count and end the
   doubling lottery of the longest pause.
4. **Memory**: the sweep's holes are never reused (no free lists; SWEEP.md
   option (a)); the C++'s mark-sweep reuses them, most of the large heaps'
   +23-58 %.
5. Cycles moved with load by up to 1.6x between batches on the same build
   (2 x large 8 `msweep` 1.64x the C++ at load 24-36, 1.04x at 16-19): the
   proved phases are more memory-bound than the C++'s; the instruction
   ratios are the stable ones.
