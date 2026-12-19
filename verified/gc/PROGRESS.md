# verified/gc progress

## The marker on hosts: larger mark stack, O(1) page guess (2026-12-10)

Branch gc/marker-speed (SWEEP.md section 8). Measured: mark-stack rescans
and the page table's binary search per reference are the marker's costs
(a 1024-entry stack removes every rescan up to 128 MB; a direct page
lookup cuts mark time by 40-45 %). Crate features `large-mark-stack`
(MSTACK 1024) and `page-guess` (`pguess::guess_page` before the binary
search in `space::find_page`), set by host builds only: the full
collection -17/-39/-45 % at 6.6/26.4/105.6 MB live, the marker on par
with the C++ one. Verus: 654 verified with and without the features at
both widths; statements unchanged; device code identical.

## A non-compacting full collection: design and first pieces (2026-12-10)

Branch gc/full-nocompact-design; design document `SWEEP.md` (also
`opentoit-sandbox-artifacts/gc-sweep/README.md`). Measured on the host:
the proved full collection spends half its time marking, and its marker
alone is slower than the whole C++ mark-sweep from 32 MB live on (mark-stack
rescans, a page-table binary search per reference). Design: after the
unchanged trace, sweep (fillers between the marked objects, empty pages
freed, no reuse of holes until a compaction); compaction stays
`collect_ip`, triggered by the waste a sweep leaves; small heaps keep
compacting every time.

- `src/sweep.rs`: `sweep_page`, `sweep_pages`, `lemma_swept_otiled` (the
  swept pages are tiled for the next minor collection's card scan).
- `src/sweepst.rs`: `collect_sw` (check, `trace_ip`, sweep) with its
  statement `sw_done`: `ip_done` with every page kept and swept pages
  instead of dense ones; through the identity placement it satisfies
  `ip_collected` and `fin_done` unchanged, the hypotheses of
  `bridge::lemma_spec_collection_core_ip_w` (no new bridge).
- Verus: 653 verified at 64 and at 32 bits (636 before). Not linked;
  nothing existing changed.

## Generational collection, stage D: the core's barrier contract (2026-12-04)

Branch gc/generational-core-barrier-2 (GENERATIONAL.md section 14). The
remembered-set invariant is part of `view::Heap`'s type invariant (ghost
`young_base` and `running` in the heap model; the running stack left
out), with the device code of the core identical to before (Xtensa,
thumbv7m, riscv32imac): the card-byte permissions are part of the heap
model, so a store and its barrier are one mutation of it, in the old
order. The first version (branch gc/generational-core-barrier) stored the
card first and cost 2-4 % on the classic ESP32. The link of a mark to the
card byte (`Heap::lemma_card_byte`); `set_word`'s trusted contract and the
`Heap::new` sentence, in force since 2026-12-19 (verified/core/TRUSTED.md).
`src/grun.rs`: the running stack's card (`mark_running`,
`lemma_rs_running`).

## Stress fixes (2026-12-04)

Branch gc/stress-fixes (GENERATIONAL.md section 13). Whole crate under
three crate names, Z3 seeds 0-3, both widths: no function fails any more
(`slide::slide_obj` failed 3 runs, `weak::lemma_restore` 2). `hide(fpages_ok)`
in `slide_obj`, `places::do_obj`, `fin::fin_node`, `itrace::restore_ip`,
`itrace::weak_ip`; `split::lemma_restore_heap`; `fin_node` spun off.
`do_obj` at most 34.8 % (was 66.3 %), `fin_node` 39.8 % (was 63.8 %).
Executable code unchanged.

## The old-space chain closed; slide, collect, lemma_objs robust (2026-12-04)

Branch gc/generational-chain (GENERATIONAL.md section 12).

- `gmin::minor_collect` ensures the write-back's frame on `MINOR_DONE`;
  `tiling::theorem_next_old_tiled`: the old space of the next minor
  collection (old pages after the write-back, kept young pages appended in
  table order) is tiled, from the old pages' tiling before and
  `minor_done`. E6 (section 9, in force) keeps three derived items.
- `slide::slide`: `hide(fpages_ok)` (its pairwise order made most of the
  instantiations), `tiling::lemma_fs_room` for what the proof uses: 12-22 %
  of its limit under crate names lib/toit_gc/zzz, seeds 0-3, both widths
  (was 21-105 %, one failure).
- `statement::lemma_objs` split into `lemma_objs_live`, `lemma_objs_apart`,
  `lemma_objs_copies`, `lemma_objs_join`; `statement::collect` in its own
  Z3 instance (`spinoff_prover`). Executable code unchanged.

## Tiling of the kept pages (2026-12-04)

Branch gc/generational-density (GENERATIONAL.md section 11). The pages a
collection keeps are tiled by objects and one-word fillers, as the next
minor collection's card scan needs (`gscan::otiled`).

- Statements strengthened (opaque conjuncts, revealed only in the new
  `src/tiling.rs`): `places::places` ensures `dest::dense` (each
  destination starts its page or ends another's on its page);
  `slide::tops_ok` has `slide::tops_ends` (each non-zero top is a
  destination's end); `inplace::finish`, `inplace::collect_inplace` and
  `icollect::ip_done` carry `tiling::kept_dense`.
- `src/tiling.rs`: density of the spec placement (`lemma_pmap_dense`), the
  walks along a page's destinations, `lemma_kept_dense`, the page walk
  `lemma_kept_otiled` (`otiled` for the kept pages from
  `collected_objs` and `kept_dense`), `lemma_ip_done_dense`.
  `shrink::lemma_cimg_fillers` names the fillers a shrunk stack leaves.
- The placement loop's invariant is unchanged. `slide::slide` went from
  75.4 % to 26.6 % of its resource limit (64-bit; 45.9 % to 24.6 % at 32
  bits) through one page-step lemma; nothing in the crate is above 36 %.
- Verus: 610 verified at 64 and at 32 bits (589 before). Executable code
  unchanged: no-panic sizes as before; the device staticlib with the
  collector (xtensa-esp32-none-elf with toit-esp, thumbv7m) disassembles
  identically.
- After merging wip/collector-proofs (gspec.rs, the pinned vstd): the
  next minor collection's old space is tiled too:
  `lemma_otiled_frame`, `lemma_otiled_scatter`, `lemma_old_tiled_scatter`
  (the write-back changes only words strictly inside objects) and
  `lemma_otiled_append` (the kept pages appended after the old pages).
  Verus: 628 verified, 0 errors at 64 and at 32 bits after also merging
  proofs/robustness-2 (its `statement::lemma_collected_pages` fixes
  `statement::collect`, which failed at 64 bits under the pinned vstd on
  wip/collector-proofs 274e1a7b2 itself).

## Generational collection, stage B'': the end-to-end theorem (2026-12-04)

Branch gc/generational-b2-bridge (GENERATIONAL.md section 10.1).

- `src/gspec.rs` (bridge configuration): `theorem_minor_collection`: from
  the core's state at a collection point (the hypotheses of
  `bridge::lemma_spec_collection_core_ip_w` with `mheap_ok` and young
  objects inside the non-program heap), `minor_collect`'s precondition and
  `minor_done`, there is a state after weak processing, `zapped` from the
  saved state with its old objects untouched, whose renumbering is a spec
  `collection` and a `gc_steps` step represented by the core's heap model
  at the collector's addresses. Route: the spec shadow state `sstate`
  (young references in old objects' values nulled) is in the VM's layout
  for the shadow heap (`lemma_struct_shadow`, `lemma_sstate`), so the
  unchanged `bridge::lemma_fin_rep_w` runs on the shadow chain `ip_done`
  names; restoring the old objects gives the real state after weak
  processing (`lemma_zapped_restore`; a backing chain ending in a young
  array is young, `lemma_backing_unshadow`); then the minor bridge.
  This closes the transfer that stage B' left open.
- Verus: 602 verified at 64 and at 32 bits (589 before; 13 new items);
  `gspec` verifies with `--rlimit 5`. `THEOREMS.txt`: one new entry.

## Generational collection, stages B and B' (2026-12-04)

Branch gc/generational-stage-b (GENERATIONAL.md section 8).

- `src/gmin.rs`: `minor_collect` (check, `gather`, `collect_ip` on the
  shadow with the extended root array, `scatter`) and its statement
  `minor_done`; weak and finalizer processing change young objects only
  (`lemma_weak_young`, `lemma_unshadow`); the full-buffer path
  (`MINOR_FULL`) changes no heap word.
- `src/gbridge.rs` (bridge configuration): `lemma_bridge_minor`,
  `lemma_spec_minor` (a minor collection is a spec `collection` and a
  `gc_steps` step, the spec unchanged), `lemma_old_model`. Remaining: the
  transfer of weak processing from the shadow chain to the real heap
  (section 8.3).
- `tests/collect.rs`: `random_minor_vs_whole` (399 heaps, the minor
  collection against a whole-heap one of the same objects),
  `minor_buffer_full_changes_nothing`.
- Verus: 589 verified at 64 and at 32 bits (571 before); all new modules
  verify with `--rlimit 5`. Tiling of kept pages does not follow from the
  existing statements (section 8.4).

## Generational collection, stage A: specification and architecture (2026-12-04)

Branch gc/generational-stage-a. Design document: `GENERATIONAL.md` (also
`opentoit-sandbox-artifacts/gc-generational/README.md`). A minor collection
is a reduction to the unchanged in-place collector: a proved card scan
gathers the young references of remembered old objects into the root
array, `collect_ip` runs on the young pages, a proved write-back updates
the old slots.

- `src/gen.rs`: the minor heap (`mheap_ok`), the remembered-set invariant
  (`rs_ok`, `rs_cards`), soundness of the minor root set
  (`lemma_rs_sound`, `lemma_rs_needed`), the shadow heap and the reduction
  (`lemma_shadow_ok`, `lemma_minor_roots`, `lemma_shadow_yreach`), the
  minor statement `minor_objs` and the reduction theorem
  `lemma_minor_objs`.
- `src/gscan.rs`: `is_young`, `scan_obj`, `scan_page`, `page_clean`,
  `gather`, `scatter`, `lemma_old_words`.
- Verus: 571 verified at 64 and at 32 bits (521 before; gen 18, gscan 32);
  both modules verify with `--rlimit 5`. Nothing existing changed; no new
  trusted item. Not linked into the VM.

## Large weak maps in the in-place collector (2026-12-02)

Branch gc/weak-large. The in-place collector's weak pass used to follow a
weak map's backing list only to an `Array_`; a map with more than about
250 entries has a `LargeArray_` there (a vector of arraylets), which was
traced strongly, so such a map kept all its values. Now `itrace::
weak_large` walks the vector once and zaps every element that is a
from-space array like a plain backing array (TRUSTED.md section 6, "Large
weak maps"). The weak pass's relation admits arraylets (`weak::arraylet`
in `wchanged`); `bridge::lemma_backing` maps them to the spec's
`backing_array`, which had the large-array case already: no spec change.
New entry argument `large_cid` (`Ctx`, `entry::derive`'s postcondition,
`bridge::cids_ok`); no new trusted item.

- Verus: 521 verified at 64 and at 32 bits (518 before, the new items
  `weak_large`, `lemma_arr_hs`, `arraylet`/`in_vec`; a step of `shrink.rs`
  got explicit hints after the new `Ctx` field made it fail at 32 bits).
- Tests: `run_ip` checks `collect_ip` against the reference (now with the
  in-place order); large weak maps (zapped, kept, dead, cyclic backings),
  random heaps with array and large-array backings, random heaps without
  nodes. 30 tests per width (25 before).
- Cost: instructions in `collect_ip` for 299 random heaps without weak
  maps (callgrind, x86-64, opt-level s): 45,177,894 before and after.
  No-panic code size of the in-place collector: riscv32imac 4,782 to
  5,056 bytes (+274), thumbv7m 4,504 to 4,702 (+198), xtensa-esp32
  (toolchain toit-esp, the nopanic crate) 5,031 to 5,283 (+252).
- The copying collector (`weak.rs`, not linked) still traces a large
  backing strongly.

## Toward a full-featured collector for every process (design study, 2026-12-01)

Branch study/full-gc. The plan for growing the proved in-place collector
into the collector of every process (generations included) is in
`opentoit-sandbox-artifacts/full-gc-study/README.md`: the feature matrix of
the C++ collector against this crate, three candidate architectures (the
recommendation: non-generational first, then a "tail nursery" minor
collection on the in-place pipeline, C0 without a write barrier, C1 with
cards only for large heaps), the proof obligations with estimates, a staged
plan and the owner's open questions.

Prototype in this crate: `src/proto_gen.rs` (bridge configuration only;
proof only, used by nothing):

- `lemma_partial_is_collection`: a minor collection that keeps every old
  object and the young objects reached from the roots and the remembered
  old objects is a `toit_spec::v2::gc::collection` with the spec as it
  stands (through `gcbridge::lemma_collected`); `lemma_unremembered_not_closed`
  shows why the remembered set is needed.
- `store_field_rs`, `store_element_rs`, `copy_elements_rs`,
  `lemma_rs_alloc`: the core's existing store contracts (`Heap::set_field`,
  `set_element`, `array_copy`) keep the remembered-set invariant `rs_inv`
  (every old object holding a young reference has its card marked), and so
  does appending a young object.

8 functions, 0 errors at both widths; the module alone verifies in about
0.3 s.
