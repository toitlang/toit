# Small heaps: device-size measurement, promotion granularity, aging

## Status since 2026-12-26 (read first)

The commit of 2026-12-26 (ce4e03ced) removed aging, the old pages' tails
as waste, the cheaper minor collection's glue and the minor collection
this document builds on (GENERATIONAL.md, status). For this document, per
section:

- Sections 1, 2 and 4 (measurements): measurements of the removed
  collector; not repeated for the current one.
- Sections 5.3, 5.10 and 5.11 (the proofs that backed the amended E6 and
  E7, the VM's mutator model and both chains): the proofs still verify,
  but they are about the removed minor collection (`gmin::minor_collect`),
  which no product path calls. Section 5.10's store-path table reviewed
  the VM's stores for the code before 2026-12-26.
- Sections 3, 5.1, 5.2, 5.4 to 5.9, 6 and 7 (aging, the tails, the glue,
  its tests and model-checker jobs): about removed code and jobs.
  **Section 5.2 (what T1/T2 say with aging on) is not in force for any
  code.**

## Historical: describes the collector before 2026-12-26; not in force

Branch `gc/small-heaps` (from `gc/gen-sweep-policy` 9739ab43a; a SIDE
branch, hosts only; everything it says about T1/T2 was PROPOSED, in force
since 2026-12-19, and nothing here reaches the main line without the
owner). Durable copy, scripts, programs, prototype diffs and logs:
`opentoit-sandbox-artifacts/gc-small-heaps/`.

Tags: **[measured]** (script and log named), **[tested]**, **[read]**,
**[estimate]**, **[proved]**. No proof was added or changed on
`gc/small-heaps`; branch `gc/aging-proofs` (from it, 7ab91cacf; a side
branch) adds the proofs of section 5.3 (new module `src/gage.rs`, no
existing statement or proof changed, no trusted text changed) and corrects
section 5.2 (section 5.6); branch `gc/aging-glue` (from `gc/aging-proofs`
a789d2578; a side branch) makes an aging collection clear no card, adds the
proof-only module `src/gagekept.rs`, the model-checker job `gen-glue-age`
and the final wording (sections 5.2, 5.8, 5.9). Tags there also
**[model-checked]** (the job and its verdict named) and **[reviewed]**.
Branch `gc/mutator-model` (from `gc/aging-glue` eb56fb632; a side branch)
answers the independent review of the aging delta: the VM's mutator as a
step model and both chains as theorems (proof-only module `src/gmut.rs`),
the harness stubs that let the `gen-glue` and `gc-rebuild` families build
again, the job `gc-sweep-tails`, the cap of `TOIT_SANDBOX_GC_AGE_PCT`, and
the wording (sections 5.2 and 5.10). Branch `gc/gen-package` (from
`gc/mutator-model` c2ff4f5fd; a side branch) answers the independent review
of the mutator model: the card rows made literal, the next derivation and
the full-collection starts proved (proof-only module `src/gnext.rs`), the
H-CARDS texts rewritten, and the owner's one document (section 5.11).

## 0. Short version

- **A measurement error first.** The measurement glue of the earlier
  studies printed 8 lines (`HWC src=minor`, `MINOR`) inside every proved
  minor collection's counter window, about 4.5 Kinstr each: about 37 Kinstr
  per minor collection on the 32-bit host and 32 on the 64-bit one were the
  measurement's (section 1.2). GENSWEEP.md 8.1's "glue 45 K" of a small minor
  collection is mostly that; the real glue is 11-28 Kinstr on small heaps.
  The study's totals for proved minor collections are overstated by that much
  (alloc 100, 64-bit: 9.0x -> 8.1x of the C++; 32-bit: 1.18x -> 0.84x). All
  numbers below exclude the prints (`scripts/defer-prints.pl`).
- **Device proxy** (32-bit host, 4 kB pages, the proved-collector options;
  section 1): the C++ collector on devices DOES scavenge: its new space is one
  page (`semi_space_size_ = TOIT_PAGE_SIZE`, 4 kB there) with one-scavenge
  aging (the water mark). Against it, **the proved compacting collector
  alone costs 2.9-44x the C++'s GC instructions** on the allocating
  workloads (alloc 100 31x, 3 x alloc 200 44x, steady 17x, service 5.7x,
  device-like programs under a 256 kB cap 3.9x; only the sandboxed
  `gcload` heaps are at 0.55-1.03x), **the combined modes 0.19-1.0x** (both
  `msweep` and `mevac`, every workload). So a generational mode is worth
  having at device sizes, and the compacting collector alone is not the
  right device collector for allocating programs. The combined modes' gap
  at device sizes is **memory**, not time: peak pages 1.4-3.2x the C++'s on
  every uncapped small heap (under a heap cap of 64-256 kB all collectors
  sit at the cap).
- **Options** (section 3), ranked: (d) **aging** (a minor collection whose
  survivors fit in part of one page keeps that page young) changes no proved
  statement and T1/T2 in five sentences; (P) counting the old pages' free
  tails as waste in the sweep policy changes no statement and no T1/T2
  sentence; (e) cheaper glue (persistent sorted old starts, word-wise card
  checks) changes neither, gains little; (a) promotion into the old tail by
  evacuation, (b) a mid-page young boundary, (c) the tail nursery need new
  proofs of 6-10 agent-weeks each and change T1/T2 more.
- **Prototypes** (section 4): aging + tails-as-waste in the sweep mode
  (`msweep:a50+ac+wt`) meets the abandon criterion on the device proxy, at
  its border: **alloc 100 1.98x instructions at 0.97x peak pages, 3 x alloc
  200 1.21x at 1.20x** (prototype v2, which also had the glue savings (e));
  the committed code (without (e)) 2.03x / 0.97x and 1.27x / 1.18x (steady
  1.18-1.28x / 0.96x, service 1.67x / 1.04x, alloc 800 0.53-0.58x / 1.35x). Aging alone: alloc 100 0.97x / 1.45x, 3 x alloc 200 0.62x / 1.47x.
  On the 64-bit host (32 kB pages) no option meets it: aging trades the full
  collections for heavier minor collections (alloc 100 8.1x -> 8.9x at peak
  2.0 -> 1.5x; with `wt` 9.8x at 1.0x). Large heaps: aging is neutral or
  better (2 x large 8 1.31 -> 1.12-1.33x, mevac large 8 0.97 -> 0.83x);
  `wt` raises the longest pause there (1.4-2.7x) and is for small heaps only.
- **Implemented** (hosts, both off by default, section 5):
  `TOIT_SANDBOX_GC_AGE_PCT` (aging with precise card retention) and
  `TOIT_SANDBOX_GC_WASTE_TAILS`. Verify-mode tests: section 5.4. With aging
  on, T1/T2 must read as section 5.2 says (not changed in `entry.rs`: the
  default configuration is the one the in-force texts describe).
- **Proved** (branch `gc/aging-proofs`, section 5.3): the facts aging's
  E6/E7 argument cites are theorems now (`gage::theorem_old_tiled_aging`,
  `theorem_aging_remembered`, `theorem_aging_cards`,
  `theorem_aging_chain`), with the glue's card clause as an explicit
  hypothesis (`gage::age_cards_ok`). Section 5.2 corrected (5.6), after an
  independent review.
- **The final glue** (branch `gc/aging-glue`, section 5.8): an aging
  collection **clears no card** (option (b): at most +1.1 % GC
  instructions on the small heaps, up to 10 % less on the allocating
  ones), so `age_cards_ok` holds with the card bytes unchanged
  (`gagekept::lemma_age_cards_unchanged`, `theorem_aging_chain_kept`), the
  slot buffer and its unproved contents are gone, and the debug-only
  defect of 5.6 (whose scenario 5.8 corrects: only the running stack) is
  removed. The aging step is `TwoSpaceHeap::rust_gen_age`, model-checked by
  `gen-glue-age` (both widths, six property groups, each with a mutant).
  The owner's summary: `trusted-texts-for-approval/AGING-DELTA.md`.
- **The mutator model** (branch `gc/mutator-model`, section 5.10): after
  the independent review (`trusted-review-aging/`), the chain from a minor
  collection through the VM's mutator to the next minor collection's E7,
  `rs_ok` and tiling is a theorem both with aging
  (`gmut::theorem_minor_chain_aging`) and without
  (`gmut::theorem_minor_chain`, `theorem_chain_nothing_young`), over a step
  model that admits what the VM does (`gmut::vstep`: stack tops move,
  unmarked stores of no young reference), from a start heap that the
  memory after the collection is proved to hold. What stays review: that
  the VM's steps are such steps (H-CARDS-U/T, the mapping of 5.10) and the
  renaming at the next derivation.
- **The owner package** (branch `gc/gen-package`, section 5.11): after the
  independent review of the mutator model (`trusted-review-mutator/`), the
  renaming is a theorem given a stated embedding
  (`gnext::theorem_next_derivation`), the chain starts from each full
  collection's result (`gnext::theorem_chain_after_compaction`, `_sweep`,
  `_evacuation`), `mark_running` and the core's blob stores export their
  card facts, the two readings of a card byte agree by a lemma; H-CARDS-U/T
  say exactly what the step model needs (`array_replace` with `dest ==
  source` is reached only by trusted programs on the hosts' checked loop,
  with `TOIT_TRUSTED_CHECKED_LOOP`); one owner document,
  `trusted-texts-for-approval/README.md`, reviewed independently
  (`trusted-review-package/`) and corrected.
- **Plan** (section 6): for devices, aging + `wt` needs no proof; the two
  facts its E7 argument cites are theorems (section 5.3). For desktops' tiny heaps the remaining gap is the minor collection's
  fixed cost and whole-page promotion with 32 kB pages; only (a) addresses
  it (estimate 1.9x on alloc 100, 64-bit), at 6-10 agent-weeks.

## 1. The device proxy [measured]

### 1.1 Method

- Build: a measurement copy of the branch (`scripts/mk-msrc.sh` with
  `W32=1`: `toolchains/host32.cmake`, `-DTOIT_HOST_SMALL_PAGES=ON`, the four
  proved-collector options and the prototypes' statistics), the configuration
  `verified/check.sh --only sandbox-4k` uses (`tools/host-small-pages.sh`),
  plus the time study's glue (GC1 lines with hardware counters, user mode,
  pinned; `GENF`, `MINOR`, glue ticks). The 64-bit copy is the same glue on
  `toolchains/host.cmake`. Instruction counts repeat to the instruction
  between runs; cycles were taken at load 7-15 on 32 threads.
- Workloads: `progs/device-load.toit LIVE ROUNDS HEAP` (new: a live set of
  LIVE kB of records, then the device suite's allocating kernels per round:
  json, map/set, strings, gc-stress, tison, interpolation; HEAP > 0 caps the
  trusted heap with `core.set-max-heap-size`): 30 kB at 64 and 128 kB caps,
  60 kB at a 256 kB cap, 100 kB uncapped; GENSWEEP.md 8's small heaps
  (`small-load.toit` alloc 100, 3 x alloc 200, alloc 800, steady 200,
  service 100 x 2); the sandboxed `gcload.toit` (strings, worker).
- Modes: `gen` (the C++ collector), `comp` (`rust-inplace-all`: the proved
  compacting collector alone, what devices can enable today), `minor:g0`
  (`rust-inplace-minor-all` with `GEN_MIN_KB=0`: compacting + minor at every
  size), `msweep`, `mevac` (the combined modes, GENSWEEP.md 8 defaults).
- Logs: `logs/Q32` (gen, msweep, mevac and the prototype modes), `logs/C32`
  (comp, minor:g0), `logs/Q64`, `logs/L64` (64-bit); `logs/D32`, `logs/D64`,
  `logs/P32`, `logs/P64` are the first runs, with the print overhead.

### 1.2 The print overhead

`minor-glue.pl` (GENSWEEP.md 6) printed its 7 `HWC src=minor` lines and the
`MINOR` line between the counter reads of the collection's GC1 line; a
`fprintf` of such a line is about 4.5 Kinstr. Measured with glue ticks
(`scripts/glue-ticks.pl`) around each part of `collect_minor`: the part
"write-back" was 44.6 Kinstr per minor collection with the prints, about 1
without. `scripts/defer-prints.pl` now reads the counters around each
measurement print and subtracts them from the GC1 line. The full
collections' `RSX`/`RPH`/`GENF` lines were inside their windows too (1-3
lines each, less important); the `[rust-sweep]` trace line is off now
(`SWEEP_TRACE=0`). The C++ scavenges printed nothing inside their windows.

### 1.3 Results, 32-bit with 4 kB pages (`logs/Q32`, `logs/C32`)

Per workload: total GC Minstr / peak pages / longest collection Minstr;
medians of 2 runs.

| workload | C++ | comp | minor:g0 | msweep | mevac |
|---|---|---|---|---|---|
| device 30 kB, cap 64 kB | 1024 / 17 / 1.1 | 2683 / 16 / 1.0 | 927 / 16 / 1.0 | 996 / 16 / 1.0 | 996 / 16 / 1.0 |
| device 30 kB, cap 128 kB | 685 / 33 / 1.2 | 2869 / 18 / 1.0 | 329 / 32 / 1.0 | 338 / 32 / 1.1 | 338 / 32 / 1.1 |
| device 60 kB, cap 256 kB | 681 / 65 / 2.1 | 2657 / 25 / 1.7 | 219 / 64 / 1.8 | 183 / 64 / 1.8 | 183 / 64 / 1.8 |
| device 100 kB, no cap | 489 / 61 / 2.9 | 1426 / 36 / 2.6 | 207 / 58 / 2.6 | 93 / 86 / 2.5 | 97 / 108 / 1.5 |
| gcload strings (sandboxed) | 135 / 13 / 0.3 | 139 / 12 / 0.2 | 142 / 11 / 0.1 | 66 / 29 / 0.1 | 67 / 29 / 0.1 |
| gcload worker (sandboxed) | 151 / 20 / 0.3 | 83 / 23 / 0.3 | 105 / 23 / 0.3 | 42 / 63 / 0.4 | 30 / 71 / 0.3 |
| alloc 100 | 174 / 29 / 1.7 | 5417 / 17 / 1.5 | 671 / 28 / 1.5 | 147 / 80 / 1.6 | 146 / 76 / 1.0 |
| steady 200 | 72 / 94 / 2.7 | 1229 / 57 / 2.4 | 99 / 90 / 2.5 | 44 / 272 / 3.0 | 41 / 272 / 0.8 |
| 3 x alloc 200 | 374 / 138 / 3.2 | 16272 / 101 / 4.3 | 1011 / 164 / 4.6 | 373 / 226 / 4.8 | 376 / 233 / 2.9 |
| service 100 x 2 | 213 / 81 / 3.3 | 1210 / 51 / 4.7 | 642 / 80 / 5.0 | 187 / 122 / 5.2 | 151 / 137 / 3.2 |
| alloc 800 | 167 / 155 / 12.5 | 2626 / 131 / 11.7 | 111 / 210 / 11.9 | 63 / 244 / 4.3 | 63 / 244 / 4.3 |

Collections per run (examples): alloc 100: C++ 12619 scavenges and 7 old-space
collections; comp 3635 compactions; msweep 1303 minor + 90 full; device
60/256: C++ 11124 + 95, msweep 800 + 54. The C++ collector's scavenges cost
13-16 Kinstr each at 4 kB (a scavenge every 4 kB allocated); a proved minor
collection 55-200 Kinstr (one every 12-40 kB).

**The answer.** At device sizes a generational mode is worth having: the
combined modes cost 0.19-1.0x the C++ collector's GC instructions on every
workload (0.18-1.19x cycles) where the proved compacting collector alone
costs 2.9-44x on the allocating ones. Their longest collection is at or
below the C++'s on 9 of 11 (the C++'s longest is a mark-sweep or compaction
of the old space too). The compacting collector alone has the smallest
peak everywhere (0.38-1.15x): what the combined modes lose is memory, 1.4-3.2x
the C++'s peak pages on the uncapped small heaps, 2.2-3.6x on the sandboxed
`gcload` heaps (sweeps of 7 kB heaps, GENSWEEP.md 8.2 (b)). Under a heap cap
(64-256 kB, as a device's free memory is) every collector holds the cap.
Proof effort for devices therefore belongs to the minor collection and the
policy that keeps its memory down, not to making the compacting collector
alone faster.

The 64-bit host (32 kB pages; `logs/Q64`) is different: alloc 100 8.1x,
3 x alloc 200 6.3x, steady 1.7x, service 1.3x, alloc 800 1.4x (msweep, Minstr
against the C++). Section 2 explains why.

## 2. Where small heaps lose [measured]

**Page consumption.** Every minor collection keeps at least one page and
promotes it whole (T2). Promoted bytes and pages per MB allocated
(`scripts/perbyte.awk`, `logs/D32`): alloc 100, 32-bit: the C++ promotes
3 kB per MB, the proved minor collections 18 kB in 32 pages (128 kB of
pages, 14 % full); 64-bit: 18 kB in 16 pages of 32 kB (512 kB, 3.5 % full).
After a sweep the sparse pages stay (no compaction, the sweep's waste is the
fillers only, not the free tails above the used words), and the heap's limit
doubles the pages kept: alloc 100 (32-bit) went from 17 to 40 kept pages for
the same 54 kB live over a run (`GENF` lines).

**The minor collection's cost** per collection, Kinstr (`scripts/phases.awk`,
`logs/Q32`, `logs/Q64`, msweep):

| | glue | card scan | trace | places | finish (slide, update) | total |
|---|---|---|---|---|---|---|
| alloc 100, 32-bit | 28 | 12 | 8 | 11 | 12 | 72 |
| alloc 800, 32-bit | 86 | 39 | 47 | 68 | 95 | 337 |
| device 60/256, 32-bit | 30 | 25 | 28 | 25 | 52 | 163 |
| alloc 100, 64-bit | 11-15 | 31-35 | 5 | 13 | 9 | 69-77 |
| alloc 800, 64-bit | 45 | 49 | 51 | 80 | 104 | 328 |

The glue's parts (glue ticks, alloc 800, 32-bit): old tables with the heap
sort of the old starts 23 Kinstr, relinking and card clearing 45 Kinstr
(both linear in the old pages, about 200 there), root walk 1, nodes 0.3,
write-back 1. A C++ scavenge: 13-16 Kinstr (4 kB at 32-bit), 14-16 Kinstr
(32 kB at 64-bit).

**Why the 64-bit tiny heaps are 8x.** On alloc 100 (64-bit) the 977 minor
collections cost 68 Minstr (1.8x the C++'s 2627 scavenges), the 298 full
collections 233 Minstr: a 64 kB young space (`TRUSTED_GROWTH_PCT` gives
trusted heaps max(2, kept / 4) pages) promotes a 32 kB page per minor
collection into a heap of 4-8 pages, so the doubled limit is reached every
3 minor collections. At 4 kB pages the same program promotes 4 kB per minor
collection into a heap of 15-40 pages: 90 full collections, 52 Minstr.

## 3. Options for promotion granularity

Each with its change to the proved statements and to T1/T2, in force since
2026-12-19 (`opentoit-sandbox-artifacts/trusted-texts-for-approval/README.md`
3.1, 3.2), and an estimate from the data.

### (d) Aging: the survivors stay young while they fill little of one page

**What.** When a minor collection keeps exactly one page and its new top is
at most P % of the page, the glue does not promote it: the page list is the
old pages then that page, which stays young (the only young page), and the
allocation window opens at its new top. The next minor collection collects
the survivors again with the new objects; a page is promoted when its
survivors exceed P % or need a second page.

**Forced by the proofs?** No [read]. `gmin::minor_collect` and
`gspec::theorem_minor_collection` say nothing about what the kept pages
become; `tiling::theorem_next_old_tiled` describes the next old space as the
old pages with ALL kept pages appended, and an old space of the old pages
alone is the special case of a selection (the tiling of the old pages after
the write-back is `tiling::lemma_old_tiled_scatter`, from `minor_done` and the
write-back's frame). The remembered set is where aging differs: T1's E7
derives the invariant from "when the last collection returned no object was
young" (`gen::lemma_rs_empty_young`), which aging makes false. Its
replacement: an old object that refers to a survivor (now on the page kept
young) referred to a young object before the collection, because the old
objects' words after the collection are their words under the new address
map (`gscan::lemma_old_words`, `old_words_ok`) and the address map is
injective on live objects (`minor_objs`); so it was remembered (E7 then),
and every young slot of a remembered object was gathered (`gscan::gathered`).
Keeping the cards of every old page that holds a gathered slot whose
written-back value points into the kept page therefore keeps E7 (objects do
not span pages). The core's barrier contract is untouched (`rs_held` holds
for every young boundary; T1 already says the core adds nothing beyond the
marks).

**T1/T2 change**: five sentences (section 5.2); no formal clause of
`entry::derive_minor` changes.

**Estimate [measured, prototype]**: 32-bit: peak pages -35-48 % on the
allocating small heaps (alloc 100 80 -> 42, steady 272 -> 164, 3 x alloc 200
226 -> 203, alloc 800 244 -> 208), GC instructions -38 % to +15 %. 64-bit:
peak -25-70 %, instructions -10 % to +170 % (steady: survivors of half a
32 kB page traced again by every minor collection of a 64 kB young space).

### (P) The old pages' free tails as waste (policy)

**What.** `rust_sweep_decide`'s waste rules (compact, or evacuate in the
evacuate modes, when the waste is at least max(1 page, kept / 8)) count the
fillers only (`copying_waste_`). With minor collections most of a small
heap's waste is the free tails of promoted pages. Counting them makes the
limit collections of small heaps compact or evacuate.

**Statement / T1 / T2 change**: none (a rule of the sweep policy, which
T1/T2 do not state; SWEEP.md 6.1's (S1)-(S6) do not name the waste rule's
measure). `rust_sweep_decide` is extracted by the `gc-rebuild` jobs (section
5.5).

**Estimate [measured]**: 32-bit: peak pages to the C++'s (alloc 100 0.97x,
steady 0.96x, service 1.04x) at 1.5-2.4x more GC instructions on those
workloads (more, smaller full collections and more minor collections in a
smaller heap: the young space is a quarter of the kept pages). Large heaps:
longest pause 1.4-2.7x (`logs/L64`): small heaps only.

### (e) A cheaper minor collection (glue; no proof)

**What.** (e1) Keep the old pages' sorted starts across minor collections
(append the promoted pages by a merge) instead of a heap sort per minor
collection; (e2) test card bytes a word at a time; (e3) relink by removing
the young suffix of the page list instead of rebuilding it. The card scan
(`gscan::gather`) walks every dirty old page from its start (no object-start
table): 12-49 Kinstr; an object-start table or a dirty-card summary would be
a proof change (a new scan with its own statement) and a new trusted text
for whoever maintains the table.

**Change**: no statement, no T1/T2 sentence (T1's E6 tags `otabs_ok` and
`rust_gen_is_old` as model-checked by `gen-glue-old-tables`,
`gen-glue-is-old`: those jobs would need the persistent array; T2 describes
the resulting page list, not how it is built).

**Estimate [measured, prototype v2: e1 + e2]**: relinking and clearing 9.3 ->
8.6 Kinstr per minor collection on alloc 100 (32-bit), 45 -> 39 on alloc 800;
the sort's 4-23 Kinstr go. Below 5 % of the total on every small workload:
not worth the model-checker work now.

### (a) Promotion into the tail of the last old page (evacuation)

**What.** minor = gather + trace of the young pages + evacuation of the
survivors into the free tail of the last old page (then new pages) + update
of the roots, the young survivors and the gathered slots. The crate's
`evcopy`/`evupdate` do the copy with forwarding words and the update.

**Proof change.** `collect_ev`'s targets are from-space pages with no marked
object (`evplace::ev_ok`: `mfree(h, mk, dpg(pl, j))`), filled from offset 0
(`evcopy`'s `tdense`, `lemma_top0_mfree`), and every destination is a
from-space page (`dpg < c.nf`, `naddr` through the from-space table). An
old page's tail is not a page of the from-space table, and its prefix holds
old objects that the from-space model (`heap_ok`, `loc`, `in_from`) must not
contain. Presenting the tail as "the free part of a page" via the tiling
predicates does not reach the copy statement: the target page would have to
enter the from table with its prefix's objects as non-from objects on a
from page, which `fpages_ok`/`heap_ok` exclude. What is needed: targets
outside the from table with a start offset per target (`ev_ok`'s target
clause with `(page, offset)` from an old-page table, `tdense` from the
offset, `naddr` for old-page destinations), a new driver (`gmin`'s
`minor_collect` with `collect_ev` in place of `collect_ip`, the shadow
reduction unchanged), the end-to-end theorem (a new `gspec`), and the next
old space's tiling (the last old page's tiling extended by a dense run:
`tiling::lemma_otiled_append`'s shape). Reusable: `gscan` (gather, scatter,
`lemma_old_words`), `gen`'s reduction, `evupdate`'s update over destinations,
`evword::ev_word`, `tiling`'s frame and append lemmas. Estimate 6-10
agent-weeks (evcopy 1753 lines and evupdate 893 lines carry the from-page
assumption throughout).

**T1/T2 change**: T2's relinking sentence (no kept young page; the survivors
are in the last old page's tail and new old pages, the young pages all
freed); E6's `otiled` citation (a new theorem); E6's `old_ok` ("with the used
words it returned" stays true). E7 unchanged (nothing young after the
collection).

**Estimate [estimate from the measured parts]**: 64-bit alloc 100: about
1000 minor collections at 70-80 Kinstr plus the copy (about 2 instructions
per survivor byte) and rare full collections (promotion 18 kB per MB: the
limit doubles a few times per run): about 1.9x the C++ and peak near the
C++'s. 32-bit: like aging + `wt` in memory, at aging's time.

### (b) A mid-page young boundary; (c) the tail nursery

**What.** (b) The young space starts at a word offset inside the last old
page (survivors stay where they are, promoted in place; allocation continues
in the same page). (c) Whole-page promotion, but the mutator allocates young
objects in the promoted page's tail (T1's case T of the earlier tail-nursery
prototype).

**Proof change.** Both need the from-space to start mid-page: `ftab`
entries are page starts, `in_from`/`loc`/`ip_pages` are whole pages, and
`places` (the crate's widest proof, 2015 lines) and `slide` place objects
from a page's start ("never later, order preserving"); the update's line
words index whole pages. A start offset for the first page changes the
placement statement and its density lemma (`tiling::lemma_pmap_dense`).
Estimate 6-10 agent-weeks. (c) additionally changes T1's E6 `old_ok` (young
objects above an old page's used words) and T2's fresh-page rule.

**T1/T2 change**: E8 ("the young pages are the from-space"), T2's fresh-page
rule, E6's `old_ok`; the most of all options.

**Estimate**: as (a) in memory; slightly cheaper per minor collection (no
copy of the old survivors) but the gc-tail-nursery measurement found the
page-tail variants paid only with card marking on large heaps.

### Ranking

| option | gain at device size (32-bit, 4 kB) | gain at 64-bit tiny heaps | proof cost | T1/T2 change |
|---|---|---|---|---|
| (d) aging | memory -35-48 %, time -38..+15 % | memory -25-70 %, time -10..+170 % | none required; the facts it cites proved (5.3, `gc/aging-proofs`) | 5 sentences (E7, scope, T2 relink and cards) |
| (P) tails as waste | memory to 0.96-1.35x of the C++, time x1.5-2.4 | memory to 1.0x, time x1.2-1.9 | none | none |
| (d) + (P) | **meets the criterion, at its border** (alloc 100 1.98-2.03x / 0.97x, 3 x 200 1.21-1.27x / 1.18-1.20x) | does not (9.8x / 1.0x) | as (d) | as (d) |
| (e) glue | under 5 % | under 10 % | none | none (model-checker jobs) |
| (a) tail evacuation | as (d)+(P) in memory, time as (d) [estimate] | about 1.9x / 1.0-1.3x [estimate] | 6-10 agent-weeks | T2 relink, E6 citation |
| (b), (c) mid-page boundary | as (a) | as (a) | 6-10 agent-weeks | E6, E8, T2 fresh page |

## 4. Prototypes and measurements against the abandon criterion [measured]

Criterion (from the task): alloc 100 and 3 x alloc 200 within 2x of the C++
collector's total GC instructions at no more than 1.3x its peak pages.

Prototype diffs: `proto-v1.diff` (aging without card clearing, `wt`),
`proto-v2.diff` (v1 + precise card retention `AGE_CARDS` + (e1) + (e2)).
Verify mode (`TOIT_SANDBOX_GC_VERIFY=1`: the remembered-set invariant
checked for every old object before every minor collection, the heap after)
on alloc 100, steady 200, service 100 x 2 and device 60/256 in both combined
modes at both widths: no stop [tested].

32-bit, 4 kB pages (`logs/Q32`), against the C++: instructions / peak pages
(a50 = `AGE_PCT=50`, ac = the precise card rule, wt = tails as waste):

| workload | msweep | msweep:a50+ac | msweep:a50+ac+wt | mevac:a50+ac+wt | minor:g0+a50+ac |
|---|---|---|---|---|---|
| alloc 100 | 0.84 / 2.76 | 0.97 / 1.45 | **1.98 / 0.97** | 1.51 / 1.28 | 1.96 / 0.97 |
| 3 x alloc 200 | 1.00 / 1.64 | 0.62 / 1.47 | **1.21 / 1.20** | 0.87 / 1.46 | 1.13 / 1.19 |
| steady 200 | 0.61 / 2.89 | 0.74 / 1.74 | 1.18 / 0.96 | 0.95 / 1.19 | 1.20 / 0.96 |
| service 100 x 2 | 0.88 / 1.51 | 0.90 / 1.43 | 1.67 / 1.04 | 0.79 / 1.56 | 3.04 / 0.99 |
| alloc 800 | 0.38 / 1.57 | 0.37 / 1.34 | 0.53 / 1.35 | 0.42 / 1.25 | 0.45 / 1.34 |
| device 100, no cap | 0.19 / 1.41 | 0.20 / 1.31 | 0.42 / 0.95 | 0.31 / 1.11 | 0.43 / 0.95 |
| device 60, cap 256 kB | 0.27 / 0.98 | 0.27 / 0.98 | 0.31 / 0.98 | 0.27 / 0.98 | 0.31 / 0.98 |
| gcload strings | 0.49 / 2.23 | 0.50 / 2.23 | 0.74 / 1.92 | 0.65 / 1.62 | 1.07 / 0.92 |
| gcload worker | 0.28 / 3.15 | 0.24 / 3.10 | 0.25 / 3.10 | 0.22 / 3.10 | 0.70 / 1.15 |

64-bit, 32 kB pages (`logs/Q64`):

| workload | msweep | msweep:a50+ac | msweep:a25+ac | msweep:a50+ac+wt | msweep:a25+ac+wt |
|---|---|---|---|---|---|
| alloc 100 | 8.07 / 2.00 | 8.86 / 1.50 | 5.40 / 2.00 | 9.77 / 1.00 | 6.26 / 1.00 |
| 3 x alloc 200 | 6.29 / 2.39 | 5.79 / 1.47 | 3.45 / 2.00 | 8.02 / 1.08 | 5.16 / 1.17 |
| steady 200 | 1.68 / 5.35 | 4.67 / 1.65 | 3.80 / 1.76 | 7.25 / 0.94 | 5.60 / 0.94 |
| service 100 x 2 | 1.30 / 1.72 | 1.29 / 1.56 | 1.26 / 1.60 | 2.23 / 0.96 | 2.23 / 0.96 |
| alloc 800 | 1.38 / 2.00 | 1.27 / 1.41 | 1.27 / 1.41 | 1.68 / 1.32 | 1.63 / 1.35 |

Large heaps, 64-bit (`logs/L64`, one run each), instructions / longest /
peak against the C++: large 8 msweep 0.96 / 1.16 / 1.41, +a50+ac 0.97 /
1.27 / 1.41, +wt 1.31 / 2.65 / 1.34; mevac 0.97 / 1.21 / 1.53, +a50+ac 0.83 /
0.72 / 1.48; large 32 unchanged by aging (0.65), +wt 1.12 / 1.38; mixed 32
0.21 everywhere, +wt 0.38 / 1.10; 2 x large 8 msweep 1.31 -> 1.33 (aging),
mevac 1.37 -> 1.12. Aging hardly applies on large heaps (their minor
collections keep more than one page); `wt` must not be used there.

**Verdict.** On the device proxy (the product target) the glue/policy pair
(d) + (P) meets the criterion without any proof change; aging alone meets
the time half everywhere and halves the memory excess. On the 64-bit host no
glue/policy option meets it; there the remaining cost is structural:
whole-page promotion of 32 kB pages out of a 64 kB young space, and a minor
collection's fixed 70 Kinstr against a scavenge's 15 Kinstr. Only (a), (b)
or (c) changes the first; none of the options measured removes the second.

## 5. Implemented on the branch (hosts; off by default)

### 5.1 Code (`src/sandbox_gc.cc`, `two_space_heap.h/.cc`)

- `TOIT_SANDBOX_GC_AGE_PCT=P` (0 = off, the default; P capped at 50
  since `gc/mutator-model`, section 5.10). When a minor
  collection kept exactly one page whose new top is at most P % of a page
  (`rust_gen_age_wanted`), the page stays young: page list = old pages, then
  it; the other young pages freed; the allocation window from its new top
  (`rust_gen_age_page`); **no card byte written** (`TwoSpaceHeap::
  rust_gen_age` since `gc/aging-glue`, section 5.8; before it, on
  `gc/small-heaps` and `gc/aging-proofs`, the glue read the gathered slots
  from a slot buffer of the heap's own and cleared the cards of every old
  page holding none whose value pointed into the kept page:
  `rust_gen_age_cards`, `rust_gen_slots_`, removed). GCGEN2 gains `aged=`
  and `aged_bytes=`.
- `TOIT_SANDBOX_GC_WASTE_TAILS=1` (off by default): with generations active,
  `rust_sweep_decide`'s waste is the fillers plus the old pages' bytes above
  their used words.
  `=2`: the tails count for the system process's heap only
  (`rust_sweep_tails_counted`; DEVICE-GEN.md section 63). When the waste
  rule counts the system process's tails (1 or 2, generations active for
  its heap) the bound rule also applies to that heap; otherwise it keeps
  rule 0 (SWEEP.md 6.1; before 2026-12-20 the knob alone lifted it).
- Unchanged: `TwoSpaceHeap::collect`, `copying_allocate_slow` (the aged page
  is the current page with `copying_pages_since_gc_ = 1`: it counts as one
  young page, and the old-tail reopening at the limit, which needs
  `copying_pages_since_gc_ == 0`, does not apply), `rust_gen_after_full`,
  `rust_gen_fresh_page`, `rust_gen_relink`, every proved function.

### 5.2 What T1/T2 say with aging on (in force 2026-12-19 to 2026-12-26 as part of T1/T2; not in force since: aging was removed)

The texts in `trusted-texts-for-approval/README.md` describe the default
(aging off) and stay true for it. With `TOIT_SANDBOX_GC_AGE_PCT` > 0 they
would need, word for word (corrected on `gc/aging-proofs`, section 5.6; the
final glue of `gc/aging-glue`, section 5.8: an aging collection writes no
card byte; reworded on `gc/mutator-model` after the independent review of
the aging delta, `opentoit-sandbox-artifacts/trusted-review-aging/`,
findings F1-F10, section 5.10: the chain is now proved over the VM's step
model, the vacuous citations are gone, H-CARDS-U and H-CARDS-T are amended
in their text, and T1's E7 for the default configuration gains its own
chain theorem; the owner's summary is
`trusted-texts-for-approval/AGING-DELTA.md`). Tags: [proved] (the theorem
named), [model-checked] (the job, its verdict in sections 5.8 and 5.10),
[tested], [reviewed].

1. **T1, the scope paragraph**, "the young pages (`ftab`, `nf >= 1` pages:
   the pages the heap took since the last collection that ran, the fresh
   page that collection kept among them if it kept one, in address order)"
   gains "and, when the last collection that ran was a minor collection
   that kept its page young (aging), that page".
2. **T1, E6 `old_ok`**: "the old pages are the pages the last collection
   that ran kept, with the used words it returned" gains "; when that
   collection was a minor collection that kept its page young (aging), the
   old pages and their used words are those it was handed: it adds no old
   page and changes no entry of the records, their count or their byte
   total [model-checked: `gen-glue-age`, group `aging_old`; reviewed:
   before `rust_gen_age`, `collect_minor` only grows the record arrays
   (`rust_gen_old_reserve` may move the two arrays, copying their entries:
   `gen-glue-old-reserve`), and it returns right after an aging one]";
   "since then allocation took young pages" -> "young pages (the tail of a
   page kept young included)".
3. **T1, E6 `otiled`**, after "`tiling::theorem_next_old_tiled` after a minor
   collection": "(after a minor collection that kept its page young, the old
   pages alone, with their used words, objects, places and sizes, and the
   words between objects as after the write-back: `gage::
   theorem_old_tiled_aging` [proved]; in the debug configuration of E6 (ii)
   the verify walk after the write-back may shrink the running stack; the
   tiling then rests on E6 (ii)'s argument, not on this theorem)"; and in
   (iii) "the previous old pages, then the kept young pages in table order"
   gains "(with aging: the previous old pages only)", and "with the used
   words the collection returned [model-checked: ...]" gains "(with aging:
   those it was handed, unchanged [model-checked: `gen-glue-age`, group
   `aging_old`])".
4. **T1, E7, first bullet**, appended: "or, after a minor collection that
   kept its page young (aging), the young objects were that collection's
   survivors (and objects allocated since): the collection changes no old
   object's abstract words (their memory words after the write-back are
   those words under the new address map [proved: `gmin::minor_done`; that
   this memory holds the heap the chain below starts from,
   `gmut::aged_heap`: proved, `gmut::theorem_minor_chain_aging`'s ensures]),
   so an old object that refers to a young object after the collection
   referred to one at the card scan, and its header's card was dirty in the
   card bytes the scan read (`minor_collect`'s precondition, after
   `grun::mark_running`); after the scan the C++ cleared no card byte
   [model-checked: `gen-glue-age`, group `aging_cards`: `rust_gen_age`
   writes no card byte of the old pages, the kept page, the freed pages or
   their neighbours; reviewed: nothing else in `collect_minor` after the
   scan clears a card byte (it marks one only in the debug configuration of
   E6 (ii): a stack the verify walk shrank)]; the steps since kept the
   invariant, so that it holds at the next minor collection, and after
   `grun::mark_running` `minor_collect`'s `rs_ok` holds, and the old pages
   stay tiled [proved: `gmut::theorem_minor_chain_aging`, for runs of the
   VM's mutator as `gmut::vstep` and `gmut::vframe` state them: any word of
   any object may change; a changed old object other than the running
   stack that holds a young reference has its header's card marked, or
   held a young reference before; the running stack changes freely; a task
   switch marks the card of the stack that stops running; allocation
   appends young objects; no located old object changes its size; no card
   byte is cleared; changed old objects refer to objects of the heap; the
   running stack is young or a located old object; no word of an old page
   outside the located objects is written]; that the VM's steps are such
   steps rests on this clause's barrier bullets (the verified core's store
   contracts [proved]; H-CARDS-U, H-CARDS-T as amended), this clause's
   program-heap bullet, E1, E6 (ii) (no size change in place; the debug
   shrink of E6 (ii) excepted) and E6 `old_ok` (allocation takes young
   pages; the running stack is an object of the process heap), and the
   C++'s writing no word outside an object [reviewed: the mapping of every
   store path to a step, SMALLHEAPS.md 5.10]; the renaming into the next
   collection's index space is this derivation's [reviewed]; [tested: the
   verify mode checks this invariant, the running stack included, after
   every minor collection that kept its page young (`verify_minor_aged`)]".
5. **T2, relinking and cards**: after "...the young pages from `tn + 1` on
   are freed, each exactly once; the heap gains no page": "With aging, when
   `tn = 1` and the kept page's new top is at most `TOIT_SANDBOX_GC_AGE_PCT`
   % of a page (the percentage capped at 50), the kept page instead stays
   young: the page list is the old pages, unchanged and in their order,
   then it; the old records (`rust_gen_old_`, `rust_gen_used_`,
   `rust_gen_old_count_`, `rust_gen_old_bytes_`) unchanged; the allocation
   window over it from its new top to its end, with no current chunk and no
   reopened tail (there is no fresh page; in the stress test mode,
   `TOIT_SANDBOX_GC_STRESS`, `copying_cut_window` may cut the limit within
   the page); the other young pages freed, each exactly once, the kept page
   not; otherwise nothing of this happens and the text without aging
   applies [model-checked: `gen-glue-age`, groups `aging_when`,
   `aging_relink`, `aging_window`, `aging_old`]; the sentence 'without a
   fresh page it closes the allocation window at the last old page's top'
   and its jobs (`gen-glue-relink`, `gen-glue-fresh`) apply without aging
   only". The card bullet's list "the old pages that had a dirty card, the
   promoted pages, the fresh page" becomes "without aging: [the list]; with
   aging: none, it writes no card byte (a young page's card bytes are not
   read; they are cleared when the page becomes old, by promotion or a full
   collection, or becomes the fresh page, and re-initialised when a freed
   page is given to a space again) [model-checked: `gen-glue-age`, group
   `aging_cards`]", and its last sentence "this drops no needed mark,
   because after the collection no object is young (every survivor is on a
   kept page, now old)" becomes "this drops no needed mark: without aging
   because after the collection no object is young (every survivor is on a
   kept page, now old); with aging because it clears none". The next bullet
   ("it changes no word of an old page below its used words ...") gains
   "(with aging, the code that keeps the page young reads and writes no
   page word [model-checked: `gen-glue-age`: its pages have no memory
   behind them, ESBMC's pointer checks])". The last paragraph ("After
   either result, the next minor collection's E6-E9 are established by this
   protocol: ... and E7 holds by `gen::lemma_rs_empty_young` and the
   barriers of T1's E7") gains "(after a minor collection that kept its
   page young: the old pages alone are tiled, `gage::
   theorem_old_tiled_aging`, and E7 and the tiling at the next minor
   collection hold by `gmut::theorem_minor_chain_aging`, for the steps of
   T1's E7)".
6. **T1, E7, H-CARDS-U** (its text, not a reading of it). Old: "[assumed:
   **H-CARDS-U**: every such store marks the card of the object's header,
   and no card byte of a heap object is cleared between collections]".
   New (rewritten on `gc/gen-package` after the review of the mutator
   model, R2; the owner's consolidated text:
   `trusted-texts-for-approval/README.md` section 2): "[assumed:
   **H-CARDS-U**: between two collections that ran, (a) a store by that
   code that puts a reference into a reference slot of an existing object
   marks the card of the object's header (by the end of the C++ call that
   made the store: the set-up sites write a stack, then mark it), unless
   every reference to a young object that the object holds in a reference
   slot afterwards it held in one of its reference slots before (a copy
   within the object: `array_replace` with `dest == source`, which the C++
   primitive does not mark; reached only by trusted programs on the checked
   loop); (b) the core writes only the running task's stack without a
   barrier, and that stack has its header's card marked before the core
   writes another stack: at a task switch (`Interpreter::v2_task_transfer`,
   src/interpreter_v2.cc 190), at every exit from the core (228), before a
   collection (`v2_gc`, 326), before a C++ primitive (565) and again after
   a collection in its retry (547), and at stack growth (456); when a
   collection runs inside a stack growth after that mark (and may clear
   it, T2), the old stack is either replaced by the new one and not written
   again, or, when the growth fails for want of memory
   (`TOIT_V2_OUT_OF_MEMORY`), stays the running stack (the core throws on
   it) and is marked again when it stops running; (c) no card byte of an
   old page that is non-zero becomes zero]" (corrected after the final
   review, `trusted-review-package/`, A1, A6, A8). (a) is `vstep`'s barrier clause with
   `wr_noyoung`'s exception, (b) its clause (f) with the free choice of the
   running stack after a collection, (c) its `marks_kept`. That an aging
   collection's glue clears no card byte is T2's card bullet, not part of
   the mutator hypothesis (R2 (d)). Without aging a card cleared between
   collections could only lose a mark that no young object needed after a
   collection; with aging such a clearing can free or move a live object.
7. **T1, E7, H-CARDS-T** (its text). Old: "[assumed: **H-CARDS-T**: the
   trusted-only primitives (outside the 150) and the trusted services' C++
   keep the same invariant, and nothing writes a reference to a
   process-heap object into the program heap]". New (`gc/gen-package`):
   "[assumed: **H-CARDS-T**: the trusted-only primitives (outside the 150)
   and the trusted services' C++ keep (a) and (c) of H-CARDS-U, and nothing
   writes a reference to a process-heap object into the program heap; (b)
   is the same code for trusted processes (on the checked loop, used for a
   trusted program only when `TOIT_TRUSTED_CHECKED_LOOP` is set (hosts),
   every primitive is the C++ one, the 42 ports' C++ bodies included
   [reviewed: `array_at_put` and `list_add` store through `Array::at_put`
   and `Instance::at_put`, which mark; `array_replace` marks `dest` unless
   `dest == source`, (a)'s exception; the others store no reference or only
   Smis])]".
8. **T1, E7 and E6 (i), both configurations** (the chain without aging,
   which was prose only): E7's first bullet "[proved:
   `gen::lemma_rs_empty_young`]" gains "; with the barrier bullets below,
   the clause at the next minor collection, `minor_collect`'s `rs_ok`
   after `grun::mark_running` and the old pages' tiling [proved:
   `gmut::theorem_minor_chain` after a minor collection, from its result
   (the start heap `gmut::promoted_heap`, which the memory after the
   collection holds: its ensures); `gmut::theorem_chain_nothing_young`
   after a full collection, from 'no object is young' (T2) and the kept
   pages' tiling (`tiling::lemma_kept_otiled`)], for the steps of item 4;
   that the VM's steps are such steps [reviewed: SMALLHEAPS.md 5.10]"; and
   E6 (i)'s "What is derived here on top [reviewed]: (i) no word of an old
   page has changed since in what an object's size depends on ..., and no
   filler word has changed" gains "[proved, for the steps of item 4 (no
   located object changes its size, no filler word is written): the
   tiling's conclusion of the chain theorems; reviewed: that the VM's
   steps are such steps]".

The formal part of `entry::derive_minor` (its ensures) does not change; its
doc comment (T1 word for word) would take 1.-4. and 6.-8. E9 and T2's
refusal paragraph do not change (the slot buffer of `gc/small-heaps` is
gone). `gage::theorem_aging_cards` and `gagekept::lemma_age_cards_unchanged`
are no longer cited: with the final glue (`cp1 == cp0`) the first concludes
its own hypothesis and the second is empty (review finding F2).

### 5.3 Proofs that back the amended E6 and E7 [proved]

Branch `gc/aging-proofs`, new module `src/gage.rs` (24 verified items; no
existing statement or proof changed; no `assume`, `admit`, `external_body`
or trusted item; no rlimit raised). Vocabulary of `gen`, `gscan`, `gmin`,
`grun`, `tiling`. The next minor collection's heap is described in the
index space of the collection's heap `h`, as `tiling::
theorem_next_old_tiled` does (with aging no page is promoted, so the
located old objects `ol` are the same).

- (i) **`gage::theorem_old_tiled_aging`** (E6's tiling):

  ```rust
  pub proof fn theorem_old_tiled_aging(c, oc, h, ol, rem, st, rptr, rv, g, gk, nodes, nm, ncb, nn, tused, tn, op0, op)
      requires
          mheap_ok(c, h), old_ok(c, oc, h, ol), otiled(c, oc, h, ol, op0),
          forall|j: int| rem(j) ==> #[trigger] ol.contains_key(j),
          minor_done(c, oc, h, ol, rem, st, rptr, rv, g, gk, nodes, nm, ncb, nn, tused, tn, op),
          forall|key: (int, int)| !gslot_in(ol, gk, key) ==> #[trigger] op[key] == op0[key],
      ensures age_old_tiled(c, oc, h, ol, op),
  ```

  `age_old_tiled`: every `(oc2, h2, ol2, op2)` with `age_old` (the same
  number of pages and used words, the same located objects at the same
  places with the same sizes, and every word that starts no object and lies
  inside none, i.e. a filler, as after the write-back) is `otiled`,
  `obounds`, `oapart`. Headers and words inside objects may differ, so the
  theorem also covers the time until the next minor collection given E6
  (i)-(ii). Proof: `tiling::lemma_old_tiled_scatter`, then a transfer
  (`lemma_age_transfer`).
- (ii) **`gage::theorem_aging_remembered`** (the old slots that refer to
  survivors are exactly the gathered ones):

  ```rust
  pub proof fn theorem_aging_remembered(c, oc, h, ol, rem, st, rptr, rv, g, gk, nodes, nm, ncb, nn, tused, tn, op)
      requires
          mheap_ok(c, h), old_ok(c, oc, h, ol), rs_ok(h, rem), forall|j: int| rem(j) ==> #[trigger] ol.contains_key(j),
          0 <= ncb <= nn, nodes.len() == nn,
          minor_done(c, oc, h, ol, rem, st, rptr, rv, g, gk, nodes, nm, ncb, nn, tused, tn, op),
      ensures
          forall|j: int, k: int| ol.contains_key(j) && is_ref(obj(h, j), k) ==>
              (survivor_word(h, st, (#[trigger] op[(opg(ol, j), ooff(ol, j) + k)]).value() as int) <==> has_slot(gk, j, k)),
          forall|j: int, k: int, i: int| ol.contains_key(j) && is_ref(obj(h, j), k) && 0 <= i < h.objs.len() && copied(st, i)
              && (#[trigger] op[(opg(ol, j), ooff(ol, j) + k)]).value() == #[trigger] st.addr2[i]
              ==> obj(h, j).words[k] == AVal::Ref(i) && from(h, i) && rem(j) && has_slot(gk, j, k),
          forall|q: int| 0 <= q < gk.len() ==> survivor_word(h, st, (#[trigger] op[gslot(ol, gk, q)]).value() as int)
              && kept_word(c, st, tn, op[gslot(ol, gk, q)].value() as int),
          forall|i: int| 0 <= i < h.objs.len() && #[trigger] copied(st, i) ==> kept_word(c, st, tn, st.addr2[i] as int),
  ```

  `survivor_word(h, st, w)`: `w` is `st.addr2[i]` for a copied `i`;
  `kept_word(c, st, tn, w)`: `w % 4 == 1` and `w - 1` lies in `[fs(p), fs(p)
  + st.tus[p] * W)` for a kept page `p < tn` (the test `rust_gen_age_cards`
  makes, with `tn == 1`). The argument (`lemma_age_slot`): the slot's word
  is `wval(obj(h, j), st.addr2, k)` (`old_words_ok`); a raw word of a
  reference slot is not in the young pages (`slot_ok`), nor is an old
  object's address (`mheap_ok`), while a survivor's new address is
  (`objs_core`'s copies on pages `< tn`, `ip_pages`' `tss == fs`); so the
  value was a young reference, its object remembered (`rs_ok`) and the slot
  gathered (`gathered`), and the referent is that survivor (live addresses
  distinct). Conversely (`lemma_age_gathered`): every gathered value is a
  root of the collection, hence live, hence copied. **A consequence for the
  glue: every gathered slot qualifies**, so `rust_gen_age_cards`'s value
  test never skips a slot of `op` (the words right after the write-back);
  it reads memory later, which is where the defect of section 5.6 comes
  from.
- (iii) **`gage::theorem_aging_cards`** (the invariant after the glue):

  ```rust
  pub proof fn theorem_aging_cards(c, oc, h, ol, st, rptr, rv, g, gk, nodes, nm, ncb, nn, tused, tn, op, cp0, cp1)
      requires
          mheap_ok(c, h), octx_ok(c, oc), old_ok(c, oc, h, ol), rs_ok(h, rem_bytes(ol, cp0)),
          0 <= ncb <= nn, nodes.len() == nn,
          minor_done(c, oc, h, ol, rem_bytes(ol, cp0), st, rptr, rv, g, gk, nodes, nm, ncb, nn, tused, tn, op),
          age_cards_ok(c, st, tn, ol, gk, op, cp0, cp1),
      ensures rs_ok(h, rem_bytes(ol, cp1)),
  ```

  `rs_ok(h, ...)` is about the heap before the collection; it is the
  invariant after it, because the old objects' abstract words are unchanged
  (their memory words are those words under the new address map) and every
  young object an old object refers to is a survivor (`minor_objs`'
  closure).
- (iv) **`gage::theorem_aging_chain`** (minor with aging -> mutator steps
  obeying the barrier -> the next minor collection's requires):

  ```rust
  pub proof fn theorem_aging_chain(c, oc, h, ol, st, rptr, rv, g, gk, nodes, nm, ncb, nn, tused, tn, op0, op, cp0, cp1,
                                   hs: Seq<H>, cps: Seq<Map<(int, int), PointsTo<u8>>>, xs: Seq<int>,
                                   cp3: Map<(int, int), PointsTo<u8>>, oc2: OCtx, op2: Map<(int, int), PointsTo<usize>>)
      requires
          mheap_ok(c, h), octx_ok(c, oc), old_ok(c, oc, h, ol), otiled(c, oc, h, ol, op0),
          rs_ok(h, rem_bytes(ol, cp0)),
          0 <= ncb <= nn, nodes.len() == nn,
          minor_done(c, oc, h, ol, rem_bytes(ol, cp0), st, rptr, rv, g, gk, nodes, nm, ncb, nn, tused, tn, op),
          forall|key: (int, int)| !gslot_in(ol, gk, key) ==> #[trigger] op[key] == op0[key],
          age_cards_ok(c, st, tn, ol, gk, op, cp0, cp1),
          mrun(ol, hs, cps, xs),
          hs[0].objs.len() == h.objs.len(), hs[0].loc == h.loc,
          forall|j: int| 0 <= j < h.objs.len() && !from(h, j) ==> #[trigger] obj(hs[0], j) == obj(h, j),
          cps[0] == cp1, old_obj(h, xs[0]) ==> ol.contains_key(xs[0]),
          marks_kept(cps.last(), cp3), ol.contains_key(xs.last()) ==> rem_bytes(ol, cp3)(xs.last()),
          oc2.no == oc.no, forall|p: int| 0 <= p < oc.no ==> #[trigger] oend(oc2, p) == oend(oc, p),
          forall|p: int, o: int| 0 <= p < oc.no && 0 <= o < oend(oc, p) && !oobj_at(ol, p, o) && !oinside(h, ol, p, o)
              ==> #[trigger] op2[(p, o)] == op[(p, o)],
      ensures
          rs_ok_but(hs.last(), rem_bytes(ol, cps.last()), xs.last()),
          rs_ok(hs.last(), rem_bytes(ol, cp3)),
          otiled(c, oc2, hs.last(), ol, op2), obounds(oc2, hs.last(), ol), oapart(hs.last(), ol),
  ```

  `mrun`: every step is `mstep`: `mstore` (one object's words change, its
  layout does not, its references stay in the heap, the program heap is
  not written, and THE BARRIER: if the object is on an old page and is not
  the running stack, its header's card is marked), `malloc` (young objects
  appended), or `mswitch` (the stack that stops running gets its header's
  card marked when it is on an old page); in every step no card byte is
  cleared (`marks_kept`). `cp3` is `grun::mark_running`'s result. The
  first conclusion is `entry::entry_minor_ok`'s E7 clause, the second
  `gmin::minor_collect`'s precondition (via `grun::lemma_rs_running`), the
  third E6's tiling. Invariant: `mut_inv` (`rs_ok_but` for the running
  stack, the running stack young or on an old page, the old objects'
  references inside the heap), kept by every step (`lemma_mstep_inv`).

  **There was no chain theorem for the non-aging case to extend.** `grun`
  has `lemma_rs_running` only; the non-aging chain is `gen::
  lemma_rs_empty_young` (after the collection), the core's barrier
  contracts (`view::rs_inv`, stage D, for the verified core's stores) and
  `grun::lemma_rs_running` (at the next entry), composed in T1's text, not
  in a theorem. `theorem_aging_chain` is the first composed statement; its
  mutator model is abstract (the steps' barrier is a hypothesis, which the
  core's store contracts and H-CARDS-U provide for the real mutator).

  **Superseded (`gc/mutator-model`, section 5.10).** The independent
  review of the aging delta found `mstep` too narrow (F1): it keeps every
  object's layout, the running stack's top included, and asks a card mark
  for ANY store into an old object, so no run of the VM that executes a
  bytecode is an `mrun`. `gmut::theorem_minor_chain_aging` replaces (iv)
  over the VM's step model `gmut::vstep` (every `mstep` is one:
  `gmut::lemma_mstep_vstep`), and `gmut::theorem_minor_chain` is the chain
  without aging. With the final glue (`cp1 == cp0`, 5.8) (iii) concludes its
  own hypothesis (F2); it is no longer cited. The statements of (i)-(iv)
  are unchanged.

- **The glue hypothesis** (the in-force clause, `gage::age_cards_ok`, minimal
  in that every other card byte may be cleared and only non-zero bytes must
  stay non-zero):

  ```rust
  pub open spec fn age_cards_ok(c, st, tn, ol, gk, op, cp0, cp1) -> bool {
      forall|q: int, b: int| #![trigger cp1[(gslot(ol, gk, q).0, b)]]
          0 <= q < gk.len() && 0 <= b < c.pw as int / (CARD_WORDS as int)
          && kept_word(c, st, tn, op[gslot(ol, gk, q)].value() as int)
          && cp0[(gslot(ol, gk, q).0, b)].value() != 0u8
          ==> cp1[(gslot(ol, gk, q).0, b)].value() != 0u8
  }
  ```

  In words: "for every gathered slot `q` whose word after the write-back is
  a tagged address on the kept page below its new top, no card byte of the
  old page holding slot `q` that was non-zero when the card scan read the
  cards is zero after the glue". Checkable by a model-checker job over
  `rust_gen_age_cards` in the style of `gen-glue-cards`: symbolic slot
  addresses on up to two old pages, symbolic slot values, symbolic card
  bytes; property: for each slot whose value `v` has `v & 3 == 1` and
  `start <= v - 1 < start + used * W`, every non-zero card byte of its page
  is non-zero afterwards; plus `gen-glue-cards`' "only the heap's own card
  bytes are written". Not written here (on `gc/aging-glue` the glue clears
  no card and `gen-glue-age` checks `age_cards_ok` literally: 5.8).

- Checks, resource use and stress: section 5.7.

### 5.4 Tests [tested]

`build/host-all` (all four CMake options) at 0fe6ba8ae, verify mode
(`logs/ctest-summary.txt`, `logs/ctest-*.log`, `logs/rust-gc-all-*.log`):
- sandbox ctests with `AGE_PCT=50 WASTE_TAILS=1`: `rust-minor-sweep-all`
  **212/212**, `rust-minor-evacuate-all` **212/212**; the `minor-test.toit`
  runs among them use `rust-inplace-minor-all` with a one-page young space,
  so aging also ran with compacting full collections (`stress`: 160 of 210
  minor collections aged, checked after every collection);
- forced (`AGE_PCT=75 WASTE_TAILS=1 YOUNG_KB=32 GEN_FULL_EVERY=5
  SWEEP_FORCE=cycle`): 211/212 in both modes, the failure
  `cli/large-array-chain-snapshot`'s verify-mode timeout at 120 s, which
  GENSWEEP.md 5 records for the same forced configuration without aging;
- the whole host suite (`-LE flaky`, without `udp-reuse-port-test`) with
  `AGE_PCT=50 WASTE_TAILS=1`: `rust-minor-sweep-all` **1316/1316**,
  `rust-minor-evacuate-all` **1316/1316**;
- default configuration (both knobs off): see section 7.

### 5.5 Model-checker jobs whose extracted code changed

`scripts/extracted.sh` (GENSWEEP.md 8.7's list of the functions the jobs
extract) before and after: `TwoSpaceHeap::rust_sweep_decide` changed (the
`waste` variable; the `#ifdef TOIT_SANDBOX_RUST_GC_GEN` block is empty in the
configurations without the option, where `gc-rebuild` compiles it), so the
`gc-rebuild` family's policy jobs need a re-run (`gc-rebuild-sweep`,
`gc-rebuild-sweep-two`, `gc-rebuild-evac`, `gc-rebuild-evac-slots`; their
harness, `verified/cxx/harness/gc_rebuild.cc`, is unchanged, so no mutant
hash changes). No `gen-glue-*` job's function changed (`collect_minor`, which
holds the aging branch, is not extracted; `rust_gen_relink`,
`rust_gen_fresh_page`, `rust_gen_after_full`, `rust_gen_clear_cards`,
`rust_gen_old_tables` are unchanged). New unextracted glue:
`rust_gen_age_wanted`, `rust_gen_age_page`, `rust_gen_age_cards`. Not run here
(the queue is full).

### 5.6 Corrections to 5.2, and the glue against the hypothesis (`gc/aging-proofs`)

**What changed in 5.2, and why** (the proofs of 5.3 needed it, or the
text was false with aging):

1. *Item 2 (`old_ok`)*: "kept" -> "kept as old pages" was still false: an
   aging collection keeps no page as old and returns no used words for the
   old pages; the old pages are the ones it was handed, unchanged. Now
   said, with its backing (reviewed: the aging branch of `collect_minor`
   writes none of the old records; the next collection's `otabs_ok` is then
   `gen-glue-old-tables` over unchanged records).
2. *Item 3 (`otiled`)*: it cited "the first `no` pages of
   `theorem_next_old_tiled`'s old space"; that theorem only speaks about old
   spaces with the kept pages appended (a prefix needs the selection
   argument). Now cites `gage::theorem_old_tiled_aging`, which also lets
   headers and object insides change (E6 (i)). E6 (iii)'s page order ("the
   previous old pages, then the kept young pages") gains the aging case.
3. *Item 4 (E7)*: it named `lemma_old_words` and `minor_objs`'
   injectivity; the proof also needs that neither an old object's address
   nor a raw word of a reference slot lies in the young pages (`mheap_ok`,
   `slot_ok`) while every survivor's new address does (`objs_core`,
   `ip_pages`). The glue clause is now exact (`age_cards_ok`: "no non-zero
   card byte ... becomes zero", for slots whose word is on the kept page
   below its new top), its reading of the slot buffer is named as reviewed
   (below), and the steps since the collection are covered by
   `theorem_aging_chain`.
4. *Item 5 (T2)*: T2's last paragraph ("After either result ... E7 holds by
   `gen::lemma_rs_empty_young` ...") was not amended and is false with
   aging; amended. Also stated: with aging there is no fresh page (T2's
   fresh-page sentence does not apply; the young space starts at offset 0
   of the kept page, survivors below its new top, the window above), the
   old records are unchanged, the kept page's card bytes are not cleared,
   and E9's slot buffer is zero at the call (the glue's count depends on
   it). After the independent review (finding numbers of its report, kept
   with the logs): the T2 relink sentence "without a fresh page it closes
   the window at the last old page's top" and its jobs apply without aging
   only; the card bullet's list and "no object is young" are split into the
   two cases, with "none cleared when more than 64 slots qualify"; the
   aging branch's relinking and window are tagged reviewed (no job covers
   `collect_minor`); a new refusal (the slot buffer's `calloc` fails);
   E6 (iii)'s used words; the scope sentence now names the page only when
   the last collection that ran was the aging one (a full collection after
   it leaves nothing young); E7's citation of the chain says exactly what
   `mstep` assumes and from which clauses that comes (layout: E6 (ii), the
   debug shrink excepted; program heap: E7's last bullet; references in the
   heap: E1; no card cleared: H-CARDS-U, and H-CARDS-T read so), and the
   slot-buffer facts the glue uses are tagged reviewed in 5.2 itself, not
   only here.

**Checked, no condition missing** (each against the proofs):
- *Objects promoted in the same collection that refer to survivors*: none.
  The glue ages only with `tn == 1` and that page stays young, so nothing
  is promoted; the theorems hold for any `tn` with every kept page young.
- *Survivors referring to old objects*: young-to-old references need no
  card (`rs_ok` constrains old holders only).
- *Finalizer nodes and weak references*: nodes are not heap objects; a key
  on the kept page is young for `rust_gen_is_old` (it reads the old
  records only, unchanged), so E4 is unchanged; an old weak map whose
  backing array is a survivor is an old object referring to a survivor:
  covered by (ii); weak and finalizer processing change young objects only
  (`gmin::lemma_weak_young`), so the old objects' words are those (ii)
  uses.
- *The fresh-page rule*: does not apply after an aging collection (no
  fresh page; said in item 5); the policy obligation (no minor collection
  while an old page holds an object allocated since) is unchanged:
  allocation goes into the kept page, which is young.
- *A survivor page that later fills up and is promoted by a minor that
  keeps two pages*: that collection does not age; every survivor, the
  earlier ones included, is promoted, nothing is young after it, and T2's
  non-aging text and `gen::lemma_rs_empty_young` apply; the promoted
  pages' card bytes (the formerly young page's, which barriers may have
  dirtied) are cleared then (T2's "the promoted pages"). Likewise after a
  full collection.
- *The running stack*: `grun::mark_running` dirties its card before the
  scan, so its young slots were gathered and its page keeps its cards;
  afterwards as without aging (`mswitch`, `rs_ok_but`).

**`rust_gen_age_cards` against `age_cards_ok` [read; the function is gone since `gc/aging-glue`, section 5.8].** It collects every
slot `i < gathered` whose current word `v` has `v & 3 == 1` and `start <=
v - 1 < start + used * W` with `start = chunks[0]->start()` (= `ftab[0]` =
`fs(c, 0)`) and `used = tused[0]` (= `st.tus[0]`), and aging requires
`tn == 1` (`rust_gen_age_wanted`): that is `kept_word`. It then clears
(`rust_gen_clear_cards`) the card bytes of exactly the old pages whose
range contains none of the collected slot addresses, and with more than 64
such slots it clears none. A gathered slot lies in the old page of its
object (`gslot`), and the old pages are distinct chunks (E6, reviewed), so
no card byte of a qualifying slot's page is written. By (ii) every gathered
slot qualifies in `op`, the words right after the write-back.

**A DEFECT (debug configuration only; found by the independent review of
this section, confirmed in the source; its scenario is corrected and the
defect removed in section 5.8: only the running stack can be shrunk there,
and an aging collection now clears no card).** `rust_gen_age_cards` does not
read `op`: it reads the slots' words in memory after
`verify_minor_after(chunks, nf_, tn_, tused)` (src/sandbox_gc.cc: the
verify call precedes the aging branch), whose walk calls `roots_do` on
every old object. In a `TOIT_DEBUG` build run with `-Xshrink_stacks_a_lot`
in verify mode (`TOIT_SANDBOX_GC_VERIFY=1`), the configuration T1's E6
(ii) admits, that shrinks old stacks in place: `Stack::shrink_v2_for_gc`
(src/objects.cc) `memmove`s the used part of the stack down by
`reduction` words and marks no card. **Failing scenario**: a suspended
task's stack `s` lies on old page `p`; its slot `k` holds the only young
reference into the old space (to an object `y`) on that page; a minor
collection runs with aging on (`AGE_PCT` > 0), `y` survives on the kept
page and the write-back stores `y`'s new address into slot `k`;
`verify_minor_after` shrinks `s`, moving that word to slot `k - reduction`;
`rust_gen_age_cards` reads slot `k`'s address, finds another word there
(not on the kept page), skips it, and clears the cards of page `p`. Now
`s` (old, not running) holds a reference to young `y` with its header card
clean: the remembered-set invariant is false for the next minor
collection, whose card scan would skip `s`, so `y` would be freed or
moved under `s` (with the verify mode on, `verify_minor_before` stops the
VM first, naming `s`). Without aging this shrink is harmless (nothing is
young after a collection). Not fixed here (no C++ change on this
branch). Fixes, any one: keep the cards of the pages of ALL gathered slots
(drop the value test: by (ii) it removes no slot in `op` anyway); or call
`rust_gen_age_cards` before `verify_minor_after`; or let an aging
collection clear no card.

**What that rests on beyond the proofs (a gap in the backing, not a
failing behaviour; closed in section 5.8 by option (b): the slot buffer is
not read any more).** The glue learns the gathered slots from the slot
buffer: (A) entries `0 .. n - 1` are the gathered slots' addresses
(`gscan::gather` ensures it, `bufs_ok`, but `gmin::minor_collect`'s
postcondition does not export the slot buffer's contents, so after
`MINOR_DONE` nothing proved says so); (B) the count: entries up to the
first zero word, which is right only if the card scan writes no entry past
its count (true of `scan_obj`, which writes slot word `i` exactly when it
appends entry `i`, but stated nowhere) and no slot address is 0 (true of
heap pages). If (B) over-counted, the glue would dereference stale
addresses (keeping more cards: safe for the invariant, not for memory); if
it under-counted, a needed card could be cleared. Neither happens with the
current Rust; (B) also needs the buffer zero at the call, which is the
glue's own invariant (calloc'd, zeroed after each collection), resting on
(B) inductively. For a later stage (a strengthening of a proved statement,
not done here): `minor_collect` ensures `sbuf_ok(*c, *oc, ol, r.4@, *final(sp),
sptr, r.4@.len())` and `collect_minor` returns the count, which the glue
then uses instead of the zero scan; or, simplest, an aging collection
clears no card at all (meets `age_cards_ok` trivially, costs card scans).

### 5.7 Checks of the proofs (`gc/aging-proofs`)

Logs: `opentoit-sandbox-artifacts/gc-small-heaps/aging-proofs/logs/`.

- `verified/gc/check.sh`, all sections (4671a6d75): Verus **942 verified
  (plain) / 949 (host features) at 64 and at 32 bits**, 0 errors (918 /
  925 before: +24, all in `gage`); escape hatches unchanged (3 entries); 39
  tests per width; no-panic as before (`gage` is proof only).
- `verified/check.sh --only verus,verus32,verus-cargo,verus-gc,
  rlimit-margin,audit`: passed (spec 1277, core 1381 / 1383 (64) and 1383 /
  1385 (32), cargo 1950 / 1277 / 1381, gc 942 / 949); `THEOREMS.txt`
  regenerated: it gains exactly the four theorems (`theorem_old_tiled_aging`,
  `theorem_aging_remembered`, `theorem_aging_cards`, `theorem_aging_chain`).
- Resource use: every `gage` function verifies with `--rlimit 5` at both
  widths, with and without the host features; the largest is
  `lemma_age_facts` at 2.0 % of its limit (`theorem_aging_remembered` 1.25
  %).
- Stress (`gc-generational/bench_crate.sh`, the whole crate, widths 64 and
  32, crate names lib / toit_gc / zzz, Z3 seeds 0-3, 24 runs; and the same
  with the host features, a copy of the script with the feature flags):
  0 failures in 48 runs; `gage` at most 2.3 % (`lemma_age_facts`), every
  other `gage` function at most 1.3 %; the crate's widest unchanged
  (`places::lemma_inner_step` 41.1 %, `fin::fin_node` 39.8 %).
- Device staticlib against `gc/generational-consolidated-2` 5447d5a63
  (`gc-generational/cmpcode.sh`, at c811de8ac): xtensa-esp32-none-elf
  (48,959 lines, .text 120,845 bytes) and thumbv7m-none-eabi (39,924 lines,
  .text 107,174) **identical after normalization** (`cmpcode.log`).

### 5.8 The final aging glue (`gc/aging-glue`)

Branch `gc/aging-glue` (from `gc/aging-proofs` a789d2578; a side branch,
hosts only; T1/T2 as amended were PROPOSED, in force since 2026-12-19).
Durable copy, scripts and logs:
`opentoit-sandbox-artifacts/gc-small-heaps/aging-glue/`.

**The choice: (b), an aging collection clears no card [measured].** Of
the two ways to close the slot-buffer gap of 5.6, (a) exports the gathered
slots from `minor_collect` (a strengthened postcondition, an FFI result,
the glue still reading slots after the verify walk), (b) lets the glue
clear no card at all: `age_cards_ok` then holds with the card bytes
unchanged and nothing reads the buffer. (b) was measured against the
committed precise rule on the device proxy (32-bit host, 4 kB pages; two
measurement copies, `m32-base` = a789d2578 and `m32-b` = a789d2578 with
change (b), the study's glue and matrix, one run each: instruction counts
repeat; `logs/M32-base`, `logs/M32-b`, `logs/M32-compare.txt`). Total GC
instructions, (b) against the precise rule:

| workload | msweep:a50 | msweep:a50+wt | mevac:a50+wt |
|---|---|---|---|
| device 30 kB, cap 64 kB | -0.02 % | -0.09 % | -0.05 % |
| device 30 kB, cap 128 kB | +0.18 % | -0.11 % | +0.14 % |
| device 60 kB, cap 256 kB | -0.10 % | -0.23 % | -0.70 % |
| device 100 kB, no cap | -0.30 % | -0.10 % | -0.33 % |
| gcload strings | +1.05 % | +1.14 % | +0.34 % |
| gcload worker | +0.82 % | -0.26 % | +0.61 % |
| alloc 100 | -6.00 % | -1.28 % | -4.64 % |
| steady 200 | -6.61 % | -4.02 % | -6.30 % |
| 3 x alloc 200 | -10.30 % | -2.72 % | -8.82 % |
| service 100 x 2 | -0.96 % | -0.17 % | +0.24 % |
| alloc 800 | -8.02 % | -4.14 % | -8.35 % |

At most +1.14 % (under the 3 % bound; the two copies differ by up to
0.5 % on gcload and 1.7 % on service in the mode without aging, where
their code is the same: the multi-process runs are not fully
deterministic), and cheaper on the allocating
small heaps (all but `mevac` on service, +0.24 %): the card scan grows a little (alloc 100, `msweep:a50`, per
minor collection: card scan 16.3 -> 17.2 Kinstr) but the glue's slot walk
and per-page clearing go (glue 27.8 -> 22.2, total 76.2 -> 71.5 Kinstr;
`scripts/phases.awk`). Peak pages are the same on every workload (one +1
of 124), collection counts within 2 % or one collection (as much as the C++
collector's and the non-aging mode's counts move between the two runs). Against the C++ collector the
criterion configuration is now `msweep:a50+wt` alloc 100 **2.00x
instructions at 0.97x peak pages**, 3 x alloc 200 **1.23x at 1.15x**
(before: 2.03x / 0.97x and 1.24x / 1.18x in this matrix). (gc/aging-proofs'
prototype data agreed: proto-v2's `a50` without the `ac` rule against
`a50+ac`, `logs/Q32`, -2.5 % to +0.3 %.)

What (b) removes: `rust_gen_age_cards` (its 64-slot limit), the heap's slot
buffer `rust_gen_slots_` (its calloc, its two memsets, and its refusal
path: a failed calloc fell back to a full collection), E9's amended sentence and T2's added refusal,
and the clause's reliance on the slot buffer's contents (5.6 (A), (B)).
No proved statement is strengthened, no FFI result changes, no device code
changes (the C++ is under `TOIT_SANDBOX_RUST_GC_GEN`, hosts only; the
Rust crate gains a proof-only module).

**The code.** `TwoSpaceHeap::rust_gen_age(young, tused, nf, tn)`: unless
`rust_gen_age_wanted(tn, tused[0])` it returns false and does nothing;
else it rebuilds the page list (the old pages from the records, then
`young[0]`), frees `young[1 .. nf - 1]`, opens the window
(`rust_gen_age_page`) and returns true. It writes no card byte, no old
record and reads no slot, object or page word. `collect_minor` calls it
after the young pages' mark bits are cleared and returns `MINOR_DONE` when
it aged (statistics, then `verify_minor_aged` in verify mode).

**The defect of 5.6, corrected.** 5.6's failing scenario (a suspended
task's stack) cannot happen: `verify_minor_before` runs `roots_do` on
every old object but the running stack BEFORE the card scan, so in the
debug configuration every such stack is shrunk there (its gathered slots
are then the shrunk stack's), and an aggressive shrink of a stack that
did not change since does nothing (its top is already at the minimum the
same frame top gives). The one old stack `verify_minor_after` can shrink is
the RUNNING stack (`verify_minor_before` skips it). With the old glue its
page's cards could then be cleared (the moved young reference no longer
read at its slot): `age_cards_ok` was false for its slot, and the
remembered-set invariant after the glue (`theorem_aging_cards`'s
conclusion, the running stack included) too. It was masked in practice
(the running stack is exempt at the next derivation, `rs_ok_but`;
`grun::mark_running` marks it before the next scan; the format-2 glue marks
it at every task switch and after every collection in a primitive,
src/interpreter_v2.cc), but it falsified the proved statement's
hypothesis. Fixed by (b): the glue reads no slot, so what moves words
before it cannot mislead it, and it clears no card. Moreover a stack the
minor verify walks shrink now has its card marked
(`rust_minor_verify_roots`, TOIT_DEBUG only; in `src/sandbox_gc.cc`, not in
`Stack::shrink_v2_for_gc`: the compiler binary links src/objects.cc without
the card table), so the shrink is a store with its barrier.

What runs between the collector's return and `rust_gen_age` [reviewed,
src/sandbox_gc.cc]: (1) the result checks (fallback, `tn <= nf`); (2) the
write-back of the roots into `iterate_roots`' slots: `ObjectHeap::task_`,
the `global_variables_` array, the external roots' and object notifiers'
slots, all C++ memory, no heap word; (3) `rust_gen_apply_verdicts` (the
malloc'd nodes and the heap's finalizer lists); (4) per kept page the
chunk-end sentinel at its new top (a word of the young page) and the live
byte count; (5) in verify mode `verify_minor_after`: mark bits (metadata),
the poison of the kept pages' tails above their sentinels and of the freed
pages (young pages), and `roots_do` over every object of the old and kept
pages, which in the debug configuration shrinks the running stack if old
(above; now with its card marked) and young stacks on the kept page; (6)
the young pages' mark bits cleared. No old-space word is written and no
object moves but by the debug shrink of (5). **The non-aging path** runs
the same steps, then relinks and clears the cards of the old pages with a
dirty card, the promoted pages and the fresh page: after it no object is
young (every survivor is on a promoted page), so a word moved by the debug
shrink cannot be a young reference whose mark is needed
(`gen::lemma_rs_empty_young`): no defect there.

**Reproduction: not feasible in reasonable time.** A `TOIT_DEBUG` host
build with the four proved-collector options builds (`build/host-dbg`;
the old code with only the new verify check backported,
`logs/repro-check-backport.diff`, as `build/dbg-old`), but no generational
test runs in it, with aging off and without `-Xshrink_stacks_a_lot` alike:
shared semispace code's debug assertions fail first, (i) `SemiSpace::flush`'s
`top_ < limit_` on the window `rust_gen_fresh_page` closes at the last old
page's top (`top == limit`), and, with that relaxed locally (not
committed), (ii) `SemiSpace::used`'s single-chunk assertion, reached from
`TwoSpaceHeap::size` via `ObjectHeap::max_external_allocation`
(`primitive_task_has_messages`) for any multi-page copying heap. The debug
configuration of the sandbox copying heap is not maintained; fixing it is
outside this branch (dartino code shared with the devices'
configurations; `logs/repro-*.txt`). (Since branch fix/gen-debug-build it
runs: section 7, item 8.) The check that would have caught the
defect is now in every verify-mode run: `verify_minor_aged` checks the
remembered-set invariant for the kept page after every aging collection,
the running stack included (which `verify_minor_before` cannot: it skips
it).

**The proofs [proved].** New module `src/gagekept.rs` (2 verified items, proof
only; no existing statement or proof changed; no assume, admit,
external_body or trusted item; no rlimit raised):
`lemma_age_cards_unchanged` (`age_cards_ok(c, st, tn, ol, gk, op, cp, cp)`
for any slots and words) and `theorem_aging_chain_kept`
(`gage::theorem_aging_chain` without the glue clause, the mutator's run
starting from the card bytes `cp0` the scan read: `cps[0] == cp0`). Checks:
section 5.9. (Both superseded on `gc/mutator-model`, section 5.10: the
first is the empty proof of a trivial fact, the second inherits `mstep`'s
too narrow model; neither is cited by the wording any more.)

**The model-checker job `gen-glue-age`** (`verified/cxx/harness/gen_age.cc`,
`annotated/mc-mutants/gen-age.sh`; fast tier; LP64 and ILP32). Code under
test, extracted from src/sandbox_gc.cc: `rust_gen_age`,
`rust_gen_age_wanted`, `rust_gen_age_page` (the relink of `collect_minor`'s
aging branch moved into `rust_gen_age` so that it can be extracted). The
collector's result is constrained only by what the proofs and the glue's
own checks give (the harness cites each): `1 <= tn <= nf <= 3`, `no <= 2`
old pages with any used words below a page, new tops below a page, any
percentage in [0, 100], a gathered slot on any old page with ANY word
after the write-back (`theorem_aging_remembered` says it is a survivor's
address; the property is checked for every word) and ANY card bytes. The
pages are integer addresses with no memory behind them, so ESBMC's pointer
checks also establish that the glue reads and writes no page word (a
planted read of an old page's word is reported as a dereference failure:
`logs/mc-page-read-check.txt`; not a mutant, as ESBMC's own checks are no
property group). Groups
and their mutants (each killed by its own property, both widths):

| group | property | mutant |
|---|---|---|
| `age_cards_ok` | `gage::age_cards_ok`, literally: for the slot `q` and a card index `b < c.pw / CARD_WORDS`, if the slot's word is `kept_word` (tagged, on a kept page `p < tn` below its new top) and the card byte `(gslot(q).0, b)` was non-zero, it is non-zero after the glue; no card of a page without a qualifying slot is required to stay | `gen-glue-age-old-cards`: the old pages' cards cleared as without aging |
| `aging_cards` | no card byte is written (old pages, the kept page, freed pages, neighbours) | `gen-glue-age-freed-cards`: the freed pages' cards cleared |
| `aging_old` | the old records unchanged (`rust_gen_old_` and entries, `rust_gen_used_` and entries, count, bytes) | `gen-glue-age-records`: the kept page counted as old |
| `aging_when` | ages exactly when the percentage is positive, one page was kept, its new top at most that percentage of a page; otherwise nothing changes (list, frees, window) | `gen-glue-age-two-pages`: aging with two kept pages |
| `aging_relink` | the list is the old pages in order, then the kept page; the kept page not freed; the others freed once each; the heap never grows | `gen-glue-age-free-kept`: every young page freed |
| `aging_window` | the window is the kept page from its new top to its end; no current chunk, no reopened tail; the old bytes closed; one young page | `gen-glue-age-window`: the window from the page's start |

Verdicts (at 963b34134's src/sandbox_gc.cc; `logs/mc-gen-glue-age-4.log`):
`gen-glue-age/LP64` 0 of 470 claims failed (15.2 s, peak 0.71 GB),
`gen-glue-age/ILP32` 0 of 471 (7.0 s, 0.46 GB); all 12 mutants killed by
their own property (5.7-23.2 s; `gen-glue-age-old-cards/ILP32` after one
recheck, its first violation being `aging_cards`). Fast tier: well under
150 s, default caps. Not covered: `collect_minor`'s call site and the steps
before it (reviewed, above); `gen-glue-age` replaces 5.3's sketch of a job
over `rust_gen_age_cards` (the function is gone).

**Tests [tested]** (`build/host-all`, release, all four options, verify
mode; `logs/ctest-*.log`, `logs/ctest-summary.txt`): the minor-test ctests
with the four new aging ones (`minor-test.toit-{paths,stress}-aging`,
`...-stress-rust-minor-{sweep,evacuate}-all-aging`) **16/16**; sandbox
ctests with `AGE_PCT=50 WASTE_TAILS=1`: `rust-minor-sweep-all` **216/216**,
`rust-minor-evacuate-all` **216/216**; forced (`AGE_PCT=75 WASTE_TAILS=1
YOUNG_KB=32 GEN_FULL_EVERY=5 SWEEP_FORCE=cycle`): **215/216** in both modes, the failure
`cli/large-array-chain-snapshot`'s verify-mode timeout at 120 s, as in
5.4 and GENSWEEP.md 5 for the same forced configuration without aging;
default configuration (knobs off): **216/216** in both modes. Every aging collection of these
runs passed `verify_minor_aged`.

### 5.9 Checks (`gc/aging-glue`)

Logs: `opentoit-sandbox-artifacts/gc-small-heaps/aging-glue/logs/`.

- `verified/gc/check.sh`, all sections (cc24a9bc8's tree): Verus **944
  verified (plain) / 951 (host features) at 64 and at 32 bits**, 0 errors
  (942 / 949 before: +2, `gagekept`); escape hatches unchanged (3 entries;
  `--no-cheating`: 0 rejected locations); 39 tests per width; no-panic as
  before (`gagekept` is proof only). The first run failed on two missing
  imports of the new module (`gc-check-1-imports.log`).
- `verified/check.sh --only verus,verus32,verus-cargo,verus-gc,
  rlimit-margin,audit`: passed (spec 1277, core 1381 / 1383 (64) and 1383 /
  1385 (32), cargo 1950 / 1277 / 1381, gc as above); `THEOREMS.txt`
  regenerated (9f12a1001): it gains `gagekept::theorem_aging_chain_kept`
  and loses `gage::theorem_aging_chain` from its top-level list (the list
  holds the proof functions nothing else references; the new theorem calls
  it); `lemma_age_cards_unchanged` is referenced too.
- Resource use: `theorem_aging_chain_kept` 63.5 K of 30 M (0.21 %),
  `lemma_age_cards_unchanged` 8.9 K (0.03 %), at both widths, with and
  without the host features; rlimit margin passed; no rlimit raised.
- Stress (`gc-generational/bench_crate.sh`, the whole crate, widths 64 and
  32, crate names lib / toit_gc / zzz, Z3 seeds 0-3, 24 runs; and the same
  with the host features, `aging-proofs/scripts/bench_crate_host.sh`): 0
  failures in 48 runs (`logs/bench-crate*.log`; the scripts exit 141, a
  closed pipe of their report, after printing it); `gagekept` at most
  0.21 % (`theorem_aging_chain_kept`), `gage` at most 2.3 % as before;
  the crate's widest unchanged (`places::lemma_inner_step` 41.1 %,
  `fin::fin_node` 39.8 %).
- Device staticlib against `gc/generational-consolidated-2` 5447d5a63
  (`gc-generational/cmpcode.sh`, at 9b8e8522f): xtensa-esp32-none-elf
  (48,959 lines, .text 120,845 bytes) and thumbv7m-none-eabi (39,924 lines,
  .text 107,174) **identical after normalization** (`logs/cmpcode.log`).
- Model-checker matrix: `gen-glue-age` as in 5.8. `render.sh --check`
  passed. Verification epoch: `cmake -DMODE=check -P
  verified/verification-epoch.cmake` passed, epoch **668b7f77** unchanged
  (no watched input changed; no update). `counter-access-check.sh` found
  the new writer of the page list: `TwoSpaceHeap::rust_gen_age` now has its
  `watch`, `write` and `call` lines in `counter-access.txt` (the aging
  branch's writes were inline in `collect_minor` before, under its
  existing line); then it passed (82 accesses, all listed). `mc-pitfall-check.sh` and
  `device-mc-check.sh` exit 1, on failures that are not this branch's: 91
  inputs Clang does not parse, 60 of the `gen-glue-*` families (their
  extracted `rust_gen_after_full` calls `gc_verify_enabled`, which the
  extraction leaves undeclared) and 31 of `gc-rebuild-
  sweep*` and `gc-rebuild-evac*` (their extracted `rust_sweep_decide` calls
  `rust_sweep_cycle_next`, added by bfaefb8a4), and, following from them,
  device-mc-check's "stale entry" lines for those families (it could not
  analyze them); both pre-existing: neither the extraction nor the
  functions changed on this branch. `gen-glue-age`'s inputs parse, show no pitfall, and its
  new `device-coverage.txt` entry (pages, hosts only) is accepted as needed.
- **For the lead** (not done here): record the new mutants,
  `mutation-check.sh --record` with the filter `gen-glue-age` (the family
  and its six mutants, LP64 and ILP32: `gen-glue-age-old-cards`,
  `-freed-cards`, `-records`, `-two-pages`, `-free-kept`, `-window`); the
  `gc-rebuild` re-runs of 5.5 (their extracted text of the
  `SandboxRustCollector` class also changed now, inside
  `#ifdef TOIT_SANDBOX_RUST_GC_GEN`, which none of their configurations
  defines: the program they check is unchanged); no other job's extracted
  code changed (`gen_glue_inc`'s 14 functions are untouched).

### 5.10 The VM's mutator and both chains (`gc/mutator-model`)

Branch `gc/mutator-model` (from `gc/aging-glue` eb56fb632; a side branch,
hosts only; every trusted text on it was PROPOSED, in force since
2026-12-19). Durable copy, scripts and logs:
`opentoit-sandbox-artifacts/gc-small-heaps/mutator-model/`. It
answers the independent review of the aging delta
(`opentoit-sandbox-artifacts/trusted-review-aging/README.md`, findings
F1-F10): F1 and F2 by proofs, F3 by harness stubs, a new job and re-runs,
F4-F10 by wording (5.2, `AGING-DELTA.md`) and the `AGE_PCT` cap.

**The step model [proved module, `src/gmut.rs`].** `gage::mstep` keeps
every object's layout (a stack's top too) and asks a card mark for any
store into an old object, so no run that executes a bytecode is an
`mrun` (F1). `gmut::vstep` is one step of the VM's mutator, any number of
objects changed at once, verbatim:

```rust
pub open spec fn vstep(ol: Map<int, (int, int)>, h0: H, cp0: Map<(int, int), PointsTo<u8>>, x0: int,
                       h1: H, cp1: Map<(int, int), PointsTo<u8>>, x1: int) -> bool {
    let n0 = h0.objs.len() as int;
    // (d) Allocation appends young objects; no object changes generation.
    &&& n0 <= h1.objs.len()
    &&& forall|j: int| 0 <= j < n0 ==> (#[trigger] from(h1, j) <==> from(h0, j))
    &&& forall|j: int| n0 <= j < h1.objs.len() ==> #[trigger] from(h1, j)
    // No card byte is cleared.
    &&& marks_kept(cp0, cp1)
    // (e) No located old object changes its size.
    &&& forall|j: int| #[trigger] ol.contains_key(j) && 0 <= j < n0 ==> size(h1, j) == size(h0, j)
    // A changed old object refers to objects of the heap.
    &&& forall|j: int| 0 <= j < n0 && !from(h0, j) && #[trigger] obj(h1, j) != obj(h0, j)
            ==> refs_below(obj(h1, j), h1.objs.len() as int)
    // (a), (b) THE BARRIER: a changed old object other than the running
    // stack that holds a young reference has its header's card marked, or
    // held a young reference before.
    &&& forall|j: int| 0 <= j < n0 && !from(h0, j) && j != x0 && #[trigger] obj(h1, j) != obj(h0, j)
            && holds_young(h1, obj(h1, j)) ==> rem_bytes(ol, cp1)(j) || holds_young(h1, obj(h0, j))
    // (c), (f) A task switch marks the card of the stack that stops running;
    // the running stack is young or a located old object.
    &&& x1 != x0 && ol.contains_key(x0) ==> rem_bytes(ol, cp1)(x0)
    &&& old_obj(h1, x1) ==> ol.contains_key(x1)
}

/// The old pages' words along a run (`oms[i]` in state `i`): no step writes
/// a word of an old page of `oc`, below its used words, that starts no
/// located object and lies inside none (a filler).
pub open spec fn vframe(oc: OCtx, ol: Map<int, (int, int)>, hs: Seq<H>, oms: Seq<Map<(int, int), PointsTo<usize>>>) -> bool {
    &&& oms.len() == hs.len()
    &&& forall|i: int, p: int, o: int| 0 <= i < hs.len() - 1 && 0 <= p < oc.no && 0 <= o < oend(oc, p)
            && !oobj_at(ol, p, o) && !oinside(hs[i], ol, p, o) ==> #[trigger] oms[i + 1][(p, o)] == oms[i][(p, o)]
}
```

`holds_young(h, o)`: some reference slot of `o` (by `lay(o)`) holds a
reference to an object young in `h`; `refs_below(o, n)`: its reference
slots refer to objects `0 .. n`; `vrun`: every step of the run a `vstep`.
The barrier is stated on the new value as the proof needs it (a young
reference); the VM's barriers mark more: the header's card on every
reference store, young or old. The three shapes the real stores take, each
proved to meet the barrier clause:
- `wr_marked` (a store with the barrier: the header's card marked when the
  object is a located old one; an old object written is a located one):
  `lemma_wr_marked`;
- `wr_noyoung` (no barrier, no new young reference: every young reference
  in a reference slot afterwards was in one before): `lemma_wr_noyoung`;
- `wr_raw` (the reference slots stay where they are and each keeps its
  word or gets a raw word; for objects without reference slots any word):
  a `wr_noyoung`, `lemma_wr_raw`.
Every `gage::mstep` is a `vstep` (`lemma_mstep_vstep`), and the step that
changes nothing is one (`lemma_vstep_refl`): the model is not empty.

**Every store path of the VM, mapped to the model [reviewed].** The card
the C++ barrier marks: `GcMetadata::insert_into_remembered_set(this)`
(`gc_metadata.h`), the byte of `this >> CARD_SIZE_LOG_2` with `this` the
tagged header address: the header's card, as `gen::card_of` and the core's
`card_index` (`remembered_card.render`). No store marks a slot's card
instead.

| Path (source) | What it writes | Step |
|---|---|---|
| core `Heap::set_field`, `set_element` (view.rs, ensures `card_marked(obj)` for any value, Smi included) | a field or element of an instance or array | `wr_marked` [proved contract] |
| core `Heap::array_copy` (ensures `n != 0 ==> card_marked(dst)`, `dst == src` too) | elements | `wr_marked` [proved contract] |
| core `Heap::set_word` (checked loop; body marks, contract in force since 2026-12-19) | a field or element | `wr_marked` |
| core `set_byte_at`, `content_set`, `content_copy`, `content_fill`, `set_string_hash_field` (since `gc/gen-package` their ensures say that the bias and every card byte stay: `marks_kept` [proved contract]) | bytes of a byte array or string, a string's hash (low half of word 1) | `wr_raw` (no reference slots; `lay` unchanged: the string length is the high half) |
| core inline allocation (`register_inline`) | a new object | (d) |
| C++ allocation (`ObjectHeap::allocate_raw` -> `copying_allocate`, heap.h 276-281: "old space is never used") | a new object | (d): young pages, except the reopened old-page tail (sets `rust_gen_full_next_`) and generations off: in both no minor collection follows, so no chain ends there; the `rust_tail_chunk_` reopening is off under generations (sandbox_gc.cc 3620, 3666, 3780); large objects never go to an old page in this mode (`new_space_allocation_failure`'s old-space path is the default collector's) (review of the mutator model, R7) |
| core stores into the running stack (no barrier), its top at every exit | the running stack | (c): `j == x0` is exempt |
| C++ `Array::at_put(Object*)`, `Instance::at_put(Object*)`, `Array::fill` (objects_inline.h: mark before the store) | any value | `wr_marked` |
| C++ `Array::at_put(Smi*)`, `Instance::at_put(Smi*)` (objects.h, no barrier), `Task::detach_stack` (a Smi) | a Smi into a reference slot | `wr_raw` |
| `array_replace` (primitive_core.cc 2151: marks `dest` unless `dest == source`) | elements; within one array a `memmove` | `wr_marked`; `dest == source`: `wr_noyoung` (every value it writes was in one of the array's slots). Reached only by TRUSTED programs on the hosts' checked loop, with `TOIT_TRUSTED_CHECKED_LOOP` (case T): the verified loop runs the Rust port, which never falls back (`rarrays::rust_primitive_r`) and marks even for `dst == src`; the checked loop calls the C++ primitive for every primitive (`machine.rs` `op_primitive_cold` -> `toit_v2_primitive`), but runs no untrusted program: one the verifier did not accept is refused with or without the checked loop (primitive_programs_registry.cc 157-187, `ProcessGroup::create` process_group.cc 74-92; 94-103 is a second, device-only refusal). An earlier version of this row (`gc/gen-package` 85e77118e) said case U reached it: wrong (final review, `trusted-review-package/` A1). H-CARDS-U (a) states the exception for H-CARDS-T's sake |
| `String::_assign_hash_code`, the finalizer bit (`set_has_active_finalizer`, `clear_...`), `ByteArray::neuter`, `ByteArray::resize_external` (word 1 stays `-1 - length`) | header bit 5 (the tag is bits 1-4, the class id bits 6 and up), word 1 and the address of an external byte array | `wr_raw` (`lay` unchanged) |
| `at_put_no_write_barrier` | fresh objects only [reviewed, T1 E7] | (d)'s young objects |
| a task switch: `Interpreter::v2_task_transfer` marks `from_stack` (interpreter_v2.cc 190); the core's exit marks the running stack (228); `v2_gc` (326), after a collection in a primitive (547), before a primitive (565) | — | (f): `x1 != x0` marks `x0` |
| a non-running stack set up: `v2_start_task` writes `to_stack`'s top and frames and marks it (176); the process's first task's first frames (`prepare_process_v2`, 144); `Stack::v2_initialize_new_task` (objects_inline.h 52); `Stack::v2_copy_to` into the grown stack (objects_runtime.cc 172) | a stack's top and words | `wr_marked` (and these stacks are young in practice: just allocated) |
| stack growth (interpreter_v2.cc 456: the old stack marked; the new one young; `Task::set_stack` through `Instance::at_put`) | — | `wr_marked`, (d), (f) without a collection inside the growth. With one (`toit_v2_grow_stack` 456-468: the old stack is marked BEFORE `v2_gc`), a promoting minor collection clears that card and nothing marks it again before `set_stack(new_stack)`: (f) is NOT the justification then (review of the mutator model, R7). Harmless: the run after the inner collection starts with the new stack as the running one (`xs` is free in every chain theorem), and the old stack is not written after the collection (`v2_copy_to` reads it), so it is an unchanged object of that run. If the growth fails for want of memory (`TOIT_V2_OUT_OF_MEMORY`), the old stack stays the running stack (the core throws on it): the run after the inner collection starts with it as the exempt running stack, and it is marked again when it stops running (final review, A6) |
| primitives of the untrusted set (`[prim_cards]`: an object whose reference words changed has its header's card marked; VeriFast 97, ESBMC 11 bounded, 42 Rust ports) | anything | `wr_marked` (reference words changed), `wr_raw` (raw words only: that the layout stays is review for blobs (length, external word) and headers, VeriFast's `o_words` being an instance's fields and an array's elements only, R7). The 42 ports replace the C++ on the verified loop, the only loop untrusted programs run on (so `[unreachable]` holds for case U); only trusted programs on the hosts' checked loop (`TOIT_TRUSTED_CHECKED_LOOP`) run their C++ bodies: `array_at_put`, `list_add` through `Array::at_put`/`Instance::at_put` (marked), `array_replace` (above), the rest no reference store [reviewed; under H-CARDS-T] |
| trusted-only primitives and services (case T) | anything | H-CARDS-T (as amended in 5.2) |
| messages, finalizer and weak processing | fresh objects; malloc'd nodes, null and tombstones | (d); not heap objects |
| the program heap | not written (case U: the core's stores require `!ro`, the copy-on-write writers refuse it; case T: H-CARDS-T) | `wr_noyoung` (an old object on no old page can never be remembered) |
| sizes: a stack shrinks only in the collectors' root walks (objects.cc `Stack::roots_do`); strings and byte arrays get their length when created (heap.cc, program_heap.cc, snapshot reading) | — | (e) holds between collections; the debug shrink of E6 (ii) is inside a collection |
| no card byte cleared between collections nor by an aging collection | — | between collections: H-CARDS-U/T (c) (5.2 items 6, 7 as rewritten on `gc/gen-package`); by an aging collection's glue: T2's card bullet (model-checked `gen-glue-age`, reviewed for the rest of `collect_minor`) |
| card bytes are 0 or 1 (the core reads a mark as byte 1, `gmut` as non-zero) | — | `gnext::lemma_cards01`, `lemma_vstep_ones` [proved]: a step in the core's reading from 0/1 bytes is a `vstep`; every writer writes 0 or 1 [reviewed: the core's `mark_card` and `set_word` write `NEW_SPACE_POINTERS` (layout check: = the C++ 1), `GcMetadata::insert_into_remembered_set` (gc_metadata.h 455), `mark_running` 1u8, the clearing `memset(NO_NEW_SPACE_POINTERS)` (gc_metadata.h 76, sandbox_gc.cc 3609), a fresh table zero pages; also the default C++ collectors' scavenge and mark-sweep (two_space_heap.cc 155-169, object_memory_mark_sweep.cc 252/326/493: 1 and 0), which never run on these heaps (a heap's collector is chosen once, heap.cc 262)] |
| no word of an old page outside an object written | — | `vframe`: the core writes inside objects (`obj_fits`, proved); the C++: review (the memory-safety residual of H-GC) |

No path writes a young reference into an old object that is not running
without marking its header's card: the step model holds for the real
barrier as reviewed (the authors' review; independently reviewed in
`trusted-review-mutator/`, which corrected the growth and allocation rows),
and T1's H-CARDS-U as rewritten on `gc/gen-package` is not contradicted. (Question
(c) of the task: a non-running stack written by `v2_copy_to` or a task
start is marked by the writer itself.)

**The headline theorems [proved].** Both end in exactly
`entry::entry_minor_ok`'s E7 clause (`rs_ok_but` for the running stack)
and the parts of `gmin::minor_collect`'s precondition about cards and
tiling (`rs_ok` after `grun::mark_running`, `otiled`; with `obounds` and
`oapart`), and both take the collection's postcondition, not a free start
state (F2): the run starts from a heap defined from the collection's
result, and the ensures prove that the memory after the collection holds
it.

```rust
pub proof fn theorem_minor_chain_aging(c, oc, h, ol, st, rptr, rv, g, gk, nodes, nm, ncb, nn, tused, tn,
                                       op0, op, cp0, hf, oc2, hs, cps, xs, oms, cp3)
    requires
        mheap_ok(c, h), old_ok(c, oc, h, ol), otiled(c, oc, h, ol, op0),
        rs_ok(h, rem_bytes(ol, cp0)),
        0 <= ncb <= nn, nodes.len() == nn,
        minor_done(c, oc, h, ol, rem_bytes(ol, cp0), st, rptr, rv, g, gk, nodes, nm, ncb, nn, tused, tn, op),
        forall|key: (int, int)| !gslot_in(ol, gk, key) ==> #[trigger] op[key] == op0[key],
        minor_after(c, oc, h, ol, st, tn, op, hf),
        marks_kept(cp0, cps[0]),
        oc2.no == oc.no, forall|p: int| 0 <= p < oc.no ==> #[trigger] oend(oc2, p) == oend(oc, p),
        vrun(ol, hs, cps, xs), vframe(oc2, ol, hs, oms),
        hs[0] == aged_heap(c, h, hf, st), oms[0] == op,
        old_obj(h, xs[0]) ==> ol.contains_key(xs[0]),
        marks_kept(cps.last(), cp3), ol.contains_key(xs.last()) ==> rem_bytes(ol, cp3)(xs.last()),
    ensures
        forall|j: int| #[trigger] from(hs[0], j) <==> from(h, j),
        forall|j: int| 0 <= j < h.objs.len() && #[trigger] copied(st, j) ==> 0 <= cpg(st, j) < tn
            && hs[0].addr[j] == fs(c, cpg(st, j)) + coff(st, j) * W + 1,
        old_words_ok(oc, hs[0], ol, op, hs[0].addr),
        forall|j: int, k: int| 0 <= j < h.objs.len() && copied(st, j) && 0 <= k < size(hf, j) ==>
            (#[trigger] st.tp[(cpg(st, j), coff(st, j) + k)]).is_init()
            && st.tp[(cpg(st, j), coff(st, j) + k)].value() == wval(obj(hs[0], j), hs[0].addr, k),
        rs_ok_but(hs.last(), rem_bytes(ol, cps.last()), xs.last()),
        rs_ok(hs.last(), rem_bytes(ol, cp3)),
        otiled(c, oc2, hs.last(), ol, oms.last()), obounds(oc2, hs.last(), ol), oapart(hs.last(), ol),

pub proof fn theorem_minor_chain(c, oc, h, ol, rem, st, rptr, rv, g, gk, nodes, nm, ncb, nn, tused, tn,
                                 op0, op, hf, oc2, ol2, hs, cps, xs, oms, cp3)
    requires
        mheap_ok(c, h), old_ok(c, oc, h, ol), otiled(c, oc, h, ol, op0),
        forall|j: int| rem(j) ==> #[trigger] ol.contains_key(j),
        0 <= ncb <= nn, nodes.len() == nn,
        minor_done(c, oc, h, ol, rem, st, rptr, rv, g, gk, nodes, nm, ncb, nn, tused, tn, op),
        forall|key: (int, int)| !gslot_in(ol, gk, key) ==> #[trigger] op[key] == op0[key],
        minor_after(c, oc, h, ol, st, tn, op, hf),
        relinked(oc, h, ol, st, tn, op, oc2, ol2, oms[0]),
        vrun(ol2, hs, cps, xs), vframe(oc2, ol2, hs, oms),
        hs[0] == promoted_heap(c, h, hf, st),
        old_obj(hs[0], xs[0]) ==> ol2.contains_key(xs[0]),
        marks_kept(cps.last(), cp3), ol2.contains_key(xs.last()) ==> rem_bytes(ol2, cp3)(xs.last()),
    ensures
        forall|j: int| !(#[trigger] from(hs[0], j)),
        old_words_ok(oc, hs[0], ol, op, hs[0].addr),
        forall|j: int, k: int| 0 <= j < h.objs.len() && copied(st, j) && 0 <= k < size(hf, j) ==>
            (#[trigger] st.tp[(cpg(st, j), coff(st, j) + k)]).is_init()
            && st.tp[(cpg(st, j), coff(st, j) + k)].value() == wval(obj(hs[0], j), hs[0].addr, k),
        rs_ok_but(hs.last(), rem_bytes(ol2, cps.last()), xs.last()),
        rs_ok(hs.last(), rem_bytes(ol2, cp3)),
        otiled(c, oc2, hs.last(), ol2, oms.last()), obounds(oc2, hs.last(), ol2), oapart(hs.last(), ol2),
```

`aged_heap(c, h, hf, st)`: the objects of `h` with each survivor replaced
by its (shrunk) copy `cimg(c, obj(hf, j))`, the address map `st.addr2`, the
young objects those of `h` (survivors at their copies' places);
`promoted_heap`: the same objects and map, nothing young. `minor_after(c,
oc, h, ol, st, tn, op, hf)`: what the collection leaves with `hf` the heap
after its weak processing (the survivors young objects of `h` at their
places on the kept pages, their copies referring to objects of the heap,
the kept pages' words their copies under `st.addr2`, the old addresses
kept, and every next old space of `tiling::next_old` tiled, bounded and
apart); `lemma_minor_after` proves that such an `hf` exists from the
collection's result. `relinked`: T2's old space after a promoting
collection (the old pages, then the kept pages with their new tops; the
survivors at their copies' places; the words those after the write-back
and those the collection left). Also proved:
`theorem_chain_nothing_young` (from any heap in which nothing is young,
with any card bytes: T1's E7 after a full collection, given its start
state), and the run lemmas (`lemma_vstep_inv`, `lemma_vrun_inv`,
`lemma_vrun_frame`, `lemma_tiled_same`, `lemma_vrun_chain`). The proof
of the aging chain needs none of `gage`'s card theorems: with the cards
kept, the old objects' abstract words unchanged and the same young set,
`minor_collect`'s own `rs_ok` is the invariant at the start.

**The hypotheses and what supplies each** (the review's table, section 3,
for the new theorems):

| Hypothesis | Supplied by |
|---|---|
| `mheap_ok(c, h)` | T1 E1 at the collection (in force, on approved E1; case T: H-ROOTS-T) |
| `old_ok(c, oc, h, ol)` | T1 E6 `old_ok` (in force; reviewed, model-checked parts) |
| `otiled(c, oc, h, ol, op0)` | proved at the previous collection: this chain's tiling (with the previous run), or, after a full one, `gnext::theorem_chain_after_compaction` (from `ip_done`, through `tiling::lemma_kept_otiled`), `theorem_chain_after_sweep` (`sw_done`, `gsweep::theorem_sw_next_minor`), `theorem_chain_after_evacuation` (`ev_done`, `theorem_ev_next_minor`), each through `theorem_chain_nothing_young`; in this collection's numbering by `gnext::theorem_next_derivation` given `gnext::embeds` (`gc/gen-package`) |
| `rs_ok(h, rem_bytes(ol, cp0))` (aging only) | proved: the previous chain's `rs_ok` (this theorem, `theorem_minor_chain` or `theorem_chain_nothing_young`), i.e. `minor_collect`'s precondition after `grun::mark_running` |
| `rem` within `ol` (non-aging) | `rem_bytes(ol, _)`: by definition |
| `0 <= ncb <= nn`, `nodes.len() == nn` | T1 E4 (in force) |
| `minor_done(...)`, the write-back's frame | proved: `minor_collect`'s ensures on `MINOR_DONE` |
| `minor_after(..., hf)` | proved: `lemma_minor_after` (an `hf` exists) |
| `marks_kept(cp0, cps[0])` (aging only) | model-checked: `gen-glue-age`, group `aging_cards` (`rust_gen_age` writes no card byte); reviewed: nothing else in `collect_minor` after the scan clears one (the debug configuration marks one). Without aging: no hypothesis on the cards at all |
| `oc2.no`, `oend(oc2, p)` (aging) | model-checked: `gen-glue-age` `aging_old` (records unchanged), `gen-glue-old-tables` (tables from the records; builds again, below) |
| `relinked(...)` (non-aging) | model-checked: `gen-glue-relink` (page order, new tops as used words), `gen-glue-old-tables`; proved: the words (`op` after the write-back, `st.tp` on the kept pages); reviewed: the glue writes only the sentinel at each new top and metadata (T2's word bullet) |
| `hs[0] == aged_heap(...)` / `promoted_heap(...)` | a definition; the ensures prove the memory holds it |
| `oms[0] == op` (aging) | proved: the words after the write-back; model-checked: `rust_gen_age` reads and writes no page word (`gen-glue-age`); reviewed: the rest of `collect_minor` writes no old-page word (T2's word bullet; the debug shrink excepted) |
| `old_obj(h, xs[0]) ==> ol.contains_key(xs[0])` (aging) | T1 E7's placement of the running stack (model-checked: `gen-glue-running`); the collection does not switch tasks [reviewed] |
| `old_obj(hs[0], xs[0]) ==> ol2.contains_key(xs[0])` (non-aging) | old: as above; young: the running task's stack is reachable from the root `ObjectHeap::task_` (E2, approved), hence a survivor [reviewed] |
| `vrun(...)`, `vframe(...)` | **the glue's own hypothesis**: the core's store contracts [proved; with card bytes 0 or 1, `gnext::lemma_vstep_ones`]; H-CARDS-U, H-CARDS-T (rewritten on `gc/gen-package`: 5.2 items 6, 7) [assumed]; E1, E6 (ii), E6 `old_ok` [in force]; the mapping above [reviewed] |
| `marks_kept(cps.last(), cp3)`, the running stack's card in `cp3` | proved: `grun::mark_running`'s ensures at the next collection (`marks_kept(*old(cp), *final(cp))` is in its ensures since `gc/gen-package`; before, only the located objects' remembered set was, review R3) (or `cp3 == cps.last()` when the running stack is no old object; `run_p`/`run_o` model-checked, `gen-glue-running`) |
| the renaming into the next derivation's index space | proved, given the embedding: `gnext::theorem_next_derivation` (from E1 `mheap_ok`, E6 `old_ok` and E7's placement of the running stack at the next call, and `gnext::embeds`); `embeds` itself (that both views describe the same memory) is review (G1 with E1, E6, E8) |

Rows that were "reviewed" or "nothing" in the review's table and are now
proved: the mutator's run (`mrun`, unsatisfiable) is replaced by `vrun`
over steps the VM takes; the start state is defined and its memory link
proved; the filler words (`op2 == op`, E6 (i)) are `vframe` through the
run; the cards from the scan (`cps[0] == cp0`) need only
`marks_kept`. What stays the glue's: that the VM's steps are `vstep`s
(H-CARDS-U/T and the mapping), the tables handed to the next collection,
the running stack's place, the renaming.

**F3: the jobs behind the unchanged clauses build again.**
`verified/cxx/harness/gen_glue.cc` gains `gc_verify_enabled` (off: the
verify-mode check in `rust_gen_after_full` only reads and stops the VM on
a mismatch, and the pages there have no memory behind them);
`gc_rebuild.cc` gains `rust_sweep_cycle_next` (any step 0-2; the force knob
of the harness stays in 0-3, which covers the cycle's forces). New job
`gc-sweep-tails` (`harness/sweep_tails.cc`, `annotated/mc-mutants/
sweep-tails.sh`; fast tier, LP64 and ILP32): `rust_sweep_decide` and its
reasons extracted with the sweep, evacuation and minor options (the
`gc-rebuild` jobs compile it without the tails' block), the same state
decided with `WASTE_TAILS` off and on; `tails_late`: outside the waste rule
(try-hard, other process, bound, quota, forced, small heap) the knob changes
nothing; `tails_only_more`: it can only turn a sweep into a compaction or
an evacuation, or a compaction into an evacuation (the review's claim
omitted the last: more waste can pass the evacuation's bound where the
compaction's alone passed). Mutants: `gc-sweep-tails-small` (the knob
skips the small-heap rule) and `gc-sweep-tails-less` (the tails replace
the waste). `counter-access-check.sh` gains the configuration
`host-rgc-all` (all four options, as `build/host-all`), so that the code
under `TOIT_SANDBOX_RUST_GC_GEN` inside the sweep and evacuation glue
(`apply_sweep`'s generational block) is parsed. Verdicts: below.

**F9: the cap.** `TOIT_SANDBOX_GC_AGE_PCT` is capped at 50
(`rust_gen_age_pct`, hosts only; `gen-glue-age` keeps any percentage in
[0, 100], a superset): 50 is the largest value measured (sections 4 and
5.8: 25 and 50); a page kept young then keeps at least half a page free.
The forced test configuration's 75 (5.4, 5.8) now runs at 50.

**Checks of the proofs** (logs in `mutator-model/logs/`). New module
`src/gmut.rs`, 20 verified items, proof only; no existing statement or
proof changed (`gage.rs`, `gagekept.rs` untouched); no assume, admit,
external_body or trusted item; no rlimit raised.
- `verified/gc/check.sh`, all sections: Verus **964 verified (plain) / 971
  (host features) at 64 and at 32 bits**, 0 errors (944 / 951 before:
  +20); escape hatches unchanged (3 entries); tests and no-panic as before
  (`gc-check-2.log`).
- `verified/check.sh --only verus,verus32,verus-cargo,verus-gc,
  rlimit-margin,audit`: passed (`verified-check.log`); `THEOREMS.txt`
  regenerated: the gc crate's top-level theorems 33 -> 40
  (`theorem_minor_chain`, `theorem_minor_chain_aging`,
  `lemma_minor_after`, `lemma_mstep_vstep`, `lemma_vstep_refl`,
  `lemma_wr_marked`, `lemma_wr_noyoung`, `lemma_wr_raw`; `theorem_chain_
  nothing_young` is called by `theorem_minor_chain`, and
  `shrink::lemma_same_abstraction` leaves the list: `gmut` calls it).
- Resource use: the largest `gmut` function `lemma_tiled_same` at 439 K of
  30 M (1.46 %), then `lemma_minor_after` 0.94 %, `lemma_next_old_all_one`
  0.88 %; the same at both widths, with and without the host features;
  rlimit margin passed (nothing above 50 %).
- Stress (`gc-generational/bench_crate.sh`, widths 64 and 32, crate names
  lib / toit_gc / zzz, Z3 seeds 0-3): **0 failures in 24 runs**; `gmut` at
  most 1.46 % (`lemma_tiled_same`); the crate's widest unchanged
  (`places::lemma_inner_step` 41.1 %, `fin::fin_node` 39.8 %); with the
  host features (`aging-proofs/scripts/bench_crate_host.sh`): **0 failures
  in 24 runs**, `gmut` at most 1.46 %, the widest `fin::fin_node` 39.8 %
  (`bench-crate*.log`; both scripts exit 141, a closed pipe of their
  report, after printing it).
- Device staticlib against `gc/generational-consolidated-2` 5447d5a63
  (`gc-generational/cmpcode.sh`): xtensa-esp32-none-elf (48,959 lines,
  .text 120,845 bytes) and thumbv7m-none-eabi (39,924 lines, .text
  107,174) **identical after normalization** (`cmpcode.log`).

**Model-checker verdicts** (`mc-gen-glue.log`, `mc-gc-rebuild.log`,
`mc-gc-sweep-tails.log`; fast tier, with mutants; the model checker's
shared memory pool was busy, so jobs waited):
- `gen-glue*` (`gen-glue-age` included): **25 jobs, 0 failures; 52
  mutants, all killed by their own property** (`gen-glue-age` LP64 0/470,
  ILP32 0/471; `gen-glue-full` 0/443 and 0/449; `gen-glue-relink`,
  `-fresh`, `-skipped`, `-cards`, `-old-tables`, `-running`, ...);
- `gc-rebuild*`: **7 jobs, 0 failures** (`gc-rebuild-empty` in four ABIs,
  `gc-rebuild/ILP32`, `/ILP32-abi`, `gc-rebuild-sweep/ILP32` 0/1627, which
  extracts `rust_sweep_decide`); **15 mutants killed**;
- `gc-sweep-tails`: LP64 and ILP32 0/95; both mutants killed at both
  widths;
- `mc-pitfall-check.sh`: **passed** (1726 inputs parsed; the 91 parse
  failures of 5.9 are gone); `counter-access-check.sh`: passed (82
  accesses, all listed; `host-rgc-all` parses 30 of 46 units; its
  `--self-test` passed); `render.sh --check`: passed; the verification
  epoch check: passed, epoch 668b7f77 unchanged; `device-mc-check.sh`:
  the families that build again were analysed for the first time since
  bfaefb8a4 and needed `device-coverage.txt` lines: `gen-glue-full` and
  `gen-glue-skipped` (`rust_gen_after_full`'s verify check is
  `#ifndef TOIT_FREERTOS`), `gc-sweep-tails` (pages); with them it
  **passed** (`device-mc-check-2.log`).

**Tests** (`build/host-all`, release, all four options, verify mode,
`AGE_PCT=50 WASTE_TAILS=1`; `ctest-*.log`, `ctest-summary.txt`): the
minor-test ctests **16/16**; sandbox ctests `rust-minor-sweep-all`
**216/216**, `rust-minor-evacuate-all` **215/216**, the failure
`cli/large-array-chain-snapshot`'s 120 s timeout under the load of the
parallel checks (it passed in the rerun below); the whole host suite
(`-LE flaky`, without `udp-reuse-port-test`) in `rust-minor-evacuate-all`:
1235/1320 at first, the 85 failures 84 tests whose assets were not built
(`ninja build_test_assets` had not run: `FILE_NOT_FOUND` of snapshots and
`ar-generator`) and the timeout above; after building the assets, the 85
again (`ctest --rerun-failed`, same environment): **85/85**. So
**1320/1320**, in two passes.

**For the lead** (not done here):
- Slow-tier jobs of the re-run families, to run (`run.sh --slow` with the
  filters `gen-glue` and `gc-rebuild`; their harnesses changed, and the
  sweep and evacuation policy jobs extract the changed
  `rust_sweep_decide`): gc-rebuild/LP64, gc-rebuild-two/LP64, /ILP32,
  /ILP32-abi, /ILP32-esp32, gc-rebuild/ILP32-esp32, gc-rebuild-sweep/LP64,
  gc-rebuild-sweep-two/LP64, /ILP32, gc-rebuild-sweep-three/LP64, /ILP32,
  gc-rebuild-evac/LP64, /ILP32, gc-rebuild-evac-target/LP64, /ILP32,
  gc-rebuild-evac-two/LP64, /ILP32, gc-rebuild-evac-slots/ILP32,
  gen-glue-nodes/LP64, /ILP32, gen-glue-apply/LP64 (21 jobs), and their 18
  slow mutants (gc-rebuild-window/LP64, gc-rebuild-two-window/LP64,
  /ILP32, /ILP32-esp32, gc-rebuild-two-spare/ILP32,
  gc-rebuild-sweep-two-spare/ILP32, the eleven gc-rebuild-evac-* mutants of
  ILP32, gen-glue-nodes-old-kind/LP64, /ILP32).
- The ledger (`mutation-check.sh --record`), filters: `gen-glue` (every
  mutant of the family: its harness `gen_glue.cc` changed, and
  `gen-glue-age`'s six mutants were never recorded; `gen_age.cc` changed
  too), `gc-rebuild` (its harness `gc_rebuild.cc` changed; after the slow
  pass), `gc-sweep-tails` (new: the family and its two mutants, LP64 and
  ILP32).

### 5.11 The owner package (`gc/gen-package`)

Branch `gc/gen-package` (from `gc/mutator-model` c2ff4f5fd; a side branch,
hosts only; every trusted text on it was PROPOSED, in force since
2026-12-19). Durable copy, scripts and logs:
`opentoit-sandbox-artifacts/gc-small-heaps/gen-package/`. It
answers the independent review of the mutator model
(`opentoit-sandbox-artifacts/trusted-review-mutator/README.md`, R1-R9) and
writes the owner's one document for the generational texts
(`trusted-texts-for-approval/README.md`, superseding its 2026-12-09
version, kept as `README-2026-12-09.md`, and `AGING-DELTA.md`). No
executable code changed (no C++, no Rust that runs).

**R3, the three "proved" rows made literal [proved].**
- `grun::mark_running` ensures `marks_kept(*old(cp), *final(cp))` (every
  card byte, not only the located objects' remembered set): the chain
  theorems' hypothesis `marks_kept(cps.last(), cp3)` is its ensures now.
- The core's blob stores (`Heap::set_byte_at`, `content_set`,
  `content_copy`, `content_fill`, `set_string_hash_field`) ensure
  `final(self).bias() == old(self).bias()` and `forall|a| final(self).
  card_byte(a) == old(self).card_byte(a)`: a strengthening of proved
  postconditions (their internal helpers already ensured `cards ==
  old cards`; bodies and callers unchanged). With it `marks_kept` of those
  steps is a contract, not a reading.
- The card-byte domain: the core reads a mark as byte 1
  (`card_marked`), `gmut`/`gage` as non-zero. `gnext::cards01` (every
  card byte 0 or 1), `lemma_cards01` (on such bytes `rem_bytes` is
  `rem_ones` and `marks_kept` is `ones_kept`) and `lemma_vstep_ones` (a
  step in the core's reading from 0/1 bytes is a `vstep`). Every writer
  writes 0 or 1 [reviewed]: the core's `mark_card` and `set_word`
  (`NEW_SPACE_POINTERS`, = the C++ 1 by the layout check),
  `GcMetadata::insert_into_remembered_set` (gc_metadata.h 455),
  `mark_running` (1u8), the clearing `memset(NO_NEW_SPACE_POINTERS)`
  (gc_metadata.h 76, sandbox_gc.cc 3609), fresh tables zero pages; also
  the C++ collectors of the default configuration (two_space_heap.cc
  155-169, object_memory_mark_sweep.cc 252/326/494), which do not run on
  these heaps. So "non-zero" is modelled consistently: no writer writes
  another value.

**R4/G2, the next derivation [proved, given the embedding]** (new module
`src/gnext.rs`, section 1). `embeds(r, h2, ol2, cp2, x2, oc2, op2, h, ol,
cp, x, oc, op)`: a renaming `r` of the next derivation's objects into the
chain's last state, (m1) injective into its objects (the chain's dead
objects, young non-copied ones in `aged_heap` and old unlocated ones in
`promoted_heap`, are no image), (m2) with equal `lay` and the reference
slots' contents renamed (`rn`: `Ref(i)` to `Ref(r(i))`, raw words equal; a
shrunk stack's extra words in `cimg` lie past its layout, so no truncation
is needed), (m3) the same generation, (m4) the same running stack or the
chain's is no old object, (m5) the same located objects at the same places,
every located object of the chain an image, (m6) the same old pages, used
words and old-page words below them, (m7) the same byte at each located
object's header card.

```rust
pub proof fn theorem_next_derivation(c, oc, h, ol, cp, x, op, r, c2, oc2, h2, ol2, cp2, x2, op2, cp3)
    requires
        rs_ok_but(h, rem_bytes(ol, cp), x),
        otiled(c, oc, h, ol, op), obounds(oc, h, ol), oapart(h, ol),
        mheap_ok(c2, h2), old_ok(c2, oc2, h2, ol2),
        old_obj(h2, x2) ==> ol2.contains_key(x2),
        embeds(r, h2, ol2, cp2, x2, oc2, op2, h, ol, cp, x, oc, op),
        marks_kept(cp2, cp3), ol2.contains_key(x2) ==> rem_bytes(ol2, cp3)(x2),
    ensures
        rs_ok_but(h2, rem_bytes(ol2, cp2), x2),
        otiled(c2, oc2, h2, ol2, op2), obounds(oc2, h2, ol2), oapart(h2, ol2),
        rs_ok(h2, rem_bytes(ol2, cp3)),
```

Its requires' first two lines are literally the chain theorems' ensures
(`ol`, `oc` the chain's: `ol2`/`oc2` of `theorem_minor_chain`, `ol`/`oc2`
of the aging chain, `ol1`/`oc1` of section 2's theorems); its ensures are
literally `entry::entry_minor_ok`'s E7 conjunct, its E6 `otiled` conjunct,
and `gmin::minor_collect`'s `rs_ok(h, rem_bytes(ol, *cp))` after
`grun::mark_running` (`cp3`: its ensures), in the next index space.
Composed: `theorem_minor_chain_next`, `theorem_minor_chain_aging_next`
(each chain's requires plus the embedding; `cp3c` is the chain's own
`cp3`). Non-vacuity: `lemma_embeds_id` (every state embeds itself).

What it takes from T1's clauses at the next call, and what it proves:
- taken: E1 (`mheap_ok(c2, h2)`: a reference slot's young target is an
  object of `h2`), E6 (`old_ok(c2, oc2, h2, ol2)`: located objects are old
  objects of `h2`), E7's placement of the running stack (`old_obj(h2, x2)
  ==> ol2.contains_key(x2)`, model-checked `gen-glue-running`);
- taken as the hypothesis `embeds` (NOT proved: it says that both views
  describe the same memory): (m1)-(m2) are E1's word link at the next call
  (the objects at the same addresses hold the same words) composed with the
  refinement G1 (the chain's last state is that memory); (m3) is E8 (the
  young pages are the pages taken since the last collection that ran, plus
  the page kept young) with E6 `old_ok`'s allocation clause; (m4) E7's
  `run_p`/`run_o`; (m5) E6 `old_ok` (every non-young object of the process
  heap is located, at its address) with G1; (m6) E6 `otabs_ok`, the records
  (`gen-glue-relink`, `gen-glue-age`, `gen-glue-old-tables`) and `owords_ok`
  with `vframe`; (m7) E6 `cshape` (the same card bytes of the same pages);
- proved: E7 (`rs_ok_but`), E6's tiling (`otiled`, `obounds`, `oapart`) and
  `minor_collect`'s `rs_ok` after `mark_running`, in the next index space.
So the review's G2 is now a theorem about a stated relation; what is not
proved is exactly that the relation holds of the VM (G1 with E1, E6, E8).
It was provable as the review expected; no fact was missing.

**R6, the chain after a full collection [proved]** (`gnext` section 2).
One theorem per collection kind, from the collection's proved result to
the chain's conclusions, through `gmut::theorem_chain_nothing_young`:
- `theorem_chain_after_compaction`: from `ip_after(c, h, st, rptr, rv, rvp,
  tused, tn, hf)` (`hf` the heap after the weak passes; one exists:
  `lemma_ip_after` from `icollect::ip_done`) and the glue's handover
  `kept_handover` (the kept pages in table order with their new tops, the
  copies at their places, the kept pages' words `st.tp`), a run from
  `compacted_heap(c, hf, st)` (`gmut::promoted_heap(c, hf, hf, st)`:
  nothing young); ensures nothing young at the start, the kept pages hold
  the start heap's copies under its address map (the memory link), and the
  chain's conclusions (tiling from `tiling::lemma_kept_otiled`);
- `theorem_chain_after_sweep`: from `sw_after(c, h, mk, st, hf)`
  (`lemma_sw_after` from `sweepst::sw_done` through `gsweep::
  theorem_sw_next_minor`) and `gsweep::sw_next_old` (the glue's selection
  `pm`), a run from `swept_heap(hf, st)`;
- `theorem_chain_after_evacuation`: the same with `ev_after`,
  `lemma_ev_after` (`evst::ev_done`, `theorem_ev_next_minor`) and
  `ev_next_old`.
`gsweep::theorem_sw_next_minor` and `theorem_ev_next_minor` gained
`heap_ok(c, hf)` in their ensures (a strengthening: the chosen heap is
`heap_ok` in their proofs already). Not proved for the sweep and the
evacuation: the start heap's memory link (as the compaction's), which their
statements do not export in this form; the running stack's place at the
start stays a hypothesis in all three (a root, hence marked: reviewed).

**R2, R5, R7, R8: the texts.** H-CARDS-U and H-CARDS-T rewritten (5.2 items
6 and 7): (a) the barrier with `wr_noyoung`'s exception (`array_replace`
with `dest == source`), (b) the stopped stacks with their sites and the
growth interleaving, (c) `marks_kept` literally; the aging glue's card fact
moved to T2's card bullet. **`array_replace` with `dest == source` is
reached only by trusted programs** on the hosts' checked loop, with
`TOIT_TRUSTED_CHECKED_LOOP` (the mapping table above): the old text was
false of that case-T path, the new one is true either way. An earlier
version of this paragraph said the checked loop also runs untrusted
programs the verifier did not accept, and that `CONTRACTS.toml`'s
`[unreachable]` therefore held for the verified loop only. That was wrong
(final review, `trusted-review-package/` A1, B1, checked against the code):
an untrusted program the verifier did not accept is refused with or without
the checked loop (primitive_programs_registry.cc 157-187,
`ProcessGroup::create` process_group.cc 74-92), so untrusted programs run
only on the verified loop and `[unreachable]` ("unreachable from untrusted
code") is true. The 42 ports' C++ bodies run only for trusted programs on
the checked loop and are listed under H-CARDS-T (reviewed: `array_at_put`,
`list_add` mark through `at_put`; `array_replace` as above; the rest store
no reference or Smis).

**After the final review** (`trusted-review-package/README.md`, of
524571d92): no soundness hole; the owner text corrected (A1-A8: the
checked loop and case U; the board measurement of `gc-gen-device/
DEVICE-GEN.md` in its summary; the embedding described as one refinement
claim with the mapping; the combined modes' caveats, a trust row C1: the
start heap after a sweep or an evacuation is not linked to memory, the
handover is review only, no model-checker job; the review status; the
stack-growth failure case; a glossary; smaller corrections). No proof or
code changed in answer.
The mapping table's growth, allocation and `[prim_cards]` rows corrected
(R7); the tags cite only verdicts on this line and mark `gen-glue-nodes`,
`gen-glue-apply/LP64`, the slow `gc-rebuild*` and all `gc-rebuild-evac*`
jobs "slow tier: verdict pending on this line" (R5); R8's wording in the
owner text.

**Checks** (logs in `gen-package/logs/`). New module `src/gnext.rs`, proof
only; no existing statement weakened (`grun::mark_running`,
`gsweep::theorem_sw_next_minor`, `theorem_ev_next_minor` and five core
stores strengthened); no assume, admit, external_body or trusted item; no
rlimit raised.
- `verified/gc/check.sh`, all sections: Verus **982 verified (plain) / 989
  (host features) at 64 and at 32 bits**, 0 errors (964 / 971 before);
  escape hatches unchanged (3 entries); 39 tests at both widths; no panic
  paths, code sizes as before (`gc-check.log`).
- `verified/check.sh --only verus,verus32,verus-cargo,verus-gc,
  rlimit-margin,audit`: passed (`verified-check.log`); core 1381 / 1383
  (split) at 64 bits, 1383 / 1385 at 32, spec 1277; `THEOREMS.txt`
  regenerated, the gc crate's top-level theorems 40 -> 46 (the composed
  `gnext::theorem_minor_chain_next` and `_aging_next` call the two `gmut`
  chains, which leave the list, as do `theorem_sw_next_minor` and
  `theorem_ev_next_minor`, called by `lemma_sw_after`/`lemma_ev_after`).
- Resource use: `gnext`'s largest `lemma_embed_places` 506 K of 30 M
  (1.7 %), then `theorem_chain_after_compaction` 0.7 %; the gate's widest
  unchanged (`loader::prepare` 46.1 %, `fin::fin_node` 39.8 %).
- Device staticlib against `gc/generational-consolidated-2` 5447d5a63
  (`gc-generational/cmpcode.sh`): xtensa-esp32-none-elf (48,959 lines,
  .text 120,845) and thumbv7m-none-eabi (39,924 lines, .text 107,174)
  **identical after normalization** (`cmpcode.log`).
- Stress (`gc-generational/bench_crate.sh`, widths 64 and 32, crate names
  lib / toit_gc / zzz, Z3 seeds 0-3): **0 failures in 24 runs**; `gnext` at
  most 1.69 % (`lemma_embed_places`); the crate's widest unchanged
  (`places::lemma_inner_step` 41.1 %, `fin::fin_node` 39.8 %); with the
  host features (`aging-proofs/scripts/bench_crate_host.sh`): **0 failures
  in 24 runs**, `gnext` at most 1.69 %, the widest `fin::fin_node` 39.8 %
  (`bench-crate*.log`; both scripts exit 141, a closed pipe of their
  report, after printing it).
- Verification epoch: 668b7f77 -> **1a26eb71** (`view.rs` is a watched
  input; recorded with `cmake -DMODE=update -P
  verified/verification-epoch.cmake`).
- Tests (`build/host-all`, release, all four options, built with the host
  toit of this branch line): sandbox ctests in `rust-minor-sweep-all`,
  verify mode, `AGE_PCT=50 WASTE_TAILS=1`: **216/216**
  (`ctest-age-rust-minor-sweep-all.log`). (The first build attempt with the
  main checkout's toit as `HOST_TOIT` failed on its snapshot format:
  `host-build` rc 1 in `chain.txt`; nothing ran on it.)
- Model checker: no C++ code changed (two comments in `sandbox_gc.cc`, no
  line moved), so no job was re-run; the slow tier is still pending
  (5.10, "For the lead").

## 6. Plan

1. Devices (the product target): enable aging (`AGE_PCT` 50) and tails as
   waste in the combined sweep mode for 4 kB-page builds, once the owner
   accepts section 5.2's wording (`trusted-texts-for-approval/
   AGING-DELTA.md`); the theorems of 5.3 are proved (`gc/aging-proofs`),
   the aging glue is final and model-checked (`gc/aging-glue`, 5.8). Then
   measure on a real ESP32 (the proxy's cycles are a host's).
2. The sandboxed tiny heaps (`gcload`: 2-3x peak in every sweep mode, 1.0-1.15x
   with compaction): a small-heap floor for sweeping (`SWEEP_MIN_KB` of 16-64
   kB rather than 0; GENSWEEP.md 8.2 (b) measured 1024) is policy only.
3. Desktops' tiny heaps (64-bit, 100 kB live): (a) is the only measured
   route to within 2x (estimate 1.9x); 6-10 agent-weeks, worth it only if
   such heaps matter on hosts. Stages: A1 `ev_ok` with off-table targets and
   start offsets (evplace, evword), A2 the copy (evcopy's `tdense` from an
   offset), A3 the update over destinations (evupdate unchanged but for the
   target walk), A4 the driver and the end-to-end theorem (a `gmin` variant
   with the shadow reduction reused; `gspec`), A5 the next old space's tiling
   (`tiling` append from an offset).
4. (e) only with an object-start table for the card scan (a proof change),
   if the card scan becomes the bottleneck on device programs (it is 12-39
   Kinstr per minor collection here).

## 7. What remains, and checks

**Checks at 0fe6ba8ae** (section 5.4 for the knobs on): default
configuration (both knobs off), verify mode, sandbox ctests:
`rust-minor-sweep-all` **212/212**, `rust-minor-evacuate-all` **212/212**.
No file under `verified/` but this document changed: no proof, no Rust, no
trusted text, no `TRUSTED.toml` entry, so `verified/gc/check.sh`,
`verified/check.sh --only verus,...` and the device staticlib comparison
(`gc-generational/cmpcode.sh`) have nothing new to check (the device
staticlib is built from the unchanged crate; the C++ changes are in code
compiled only with `TOIT_SANDBOX_RUST_GC_GEN`, hosts only).

**Confirmation of the committed code** (`logs/I32`, `logs/I64`: measurement
copies of 0fe6ba8ae, one run each, prints excluded): 32-bit alloc 100
`msweep` 0.91x / 2.76x, `msweep:a50` 1.03x / 1.45x, `msweep:a50+wt` 2.03x /
0.97x, `mevac:a50+wt` 1.57x / 1.28x; 3 x alloc 200 1.06 / 1.61, 0.70 / 1.46,
1.27 / 1.18, 0.94 / 1.44; 64-bit alloc 100 8.2x / 2.0, 8.9x / 1.5, 9.8x /
1.0 (instructions / peak pages against the C++): the prototype's numbers
within the glue savings of (e).

**What remains.**
1. The independent reviews of `gc/aging-glue` (`trusted-review-aging/`)
   and of `gc/mutator-model` (`trusted-review-mutator/`) are done and
   answered (5.10, 5.11). A review of the consolidated owner document
   (`trusted-texts-for-approval/README.md`) and of `gnext`, then the
   owner's decision, before aging can be the default anywhere. G1 (that
   the VM's steps are `vstep`s and that the chain's last state and the next
   derivation describe the same memory, `gnext::embeds`) stays review.
2. For the lead (5.10): the slow-tier jobs of the re-run families and the
   ledger recording (`mutation-check.sh --record`) of the families whose
   harness changed and of the new ones.
3. A default for devices: `msweep` with `AGE_PCT=50` and `WASTE_TAILS=1` for
   4 kB-page builds measured best (section 4); `WASTE_TAILS` must stay off
   for large heaps (longest pause 1.4-2.7x), so a device default needs a
   size bound for it (for example only while the heap is under 1 MB), not
   measured here.
4. The sandboxed tiny heaps' memory in the sweep modes (2-3x; section 6.2).
5. The 64-bit tiny heaps: option (a), if desktops' 100 kB heaps matter.
6. The earlier studies' minor-collection totals (GENSWEEP.md 6 and 8,
   GENERATIONAL.md 15-16) include the print overhead of section 1.2 (about
   32-37 Kinstr per minor collection); their ratios for workloads with many
   minor collections are too high by that much. Not re-measured here except
   for the small-heap set.
7. Real-device confirmation on an ESP32 (this study is a host proxy).
8. Done (branch fix/gen-debug-build): the debug configuration runs (the
   assertions of `SemiSpace::flush` and `Space::size` admit the copying
   heap); minor-test `shrink` with `-Xshrink_stacks_a_lot` in a
   `TOIT_DEBUG` build (a release build ignores the flag) runs in-place
   shrinks of 5.6/5.8 in the minor mode, with aging and in the combined
   modes. Run by hand, not in the gate (docs/sandbox-guarantee.md 2.8 (d)).
