# VeriFast for the C++ that stays C++

**Status since 2026-12-26.** The commit 0026b19fb deleted the renderings
in `prims/` of the C++ primitive bodies that untrusted code no longer
reaches (their primitives are ports of `prims::never_falls_back` in
verified/core):
`allocating`, `array_allocation`, `array_expand`, `array_new`,
`blob_hash`, `blob_helpers`, `blob_validation`, `byte_array_access`,
`checked_conversions`, `crc`, `float_ops`, `float_raw`,
`format_integer`, `int_bits`, `integer_division`, `int_ops`,
`int_parse`, `put_bytes`, `put_float`, `read_bytes`, `string_at`,
`string_from_rune`, `strings`, `string_write`, `word_size`.
The sections of this file that list, count, link or measure them (the
primitive inventory, the per-primitive tables, the mutant lists, the
solver-time notes) describe the state before that commit and are not
maintained; what is proved of those primitives now is
verified/core/TRUSTED.md and docs/sandbox-guarantee.md section 2.4
("Primitives").

The C++ inside the sandbox's security boundary that is not ported to
Rust/Verus (the interpreter glue to the allocator and GC, the message
encoder and decoder, blob argument decoding, a few helpers) is verified
with VeriFast 26.10, unbounded, on 64-bit and 32-bit. The pilot
(verified/CXX-ANNOTATED-PILOT.md) proved this works on hand-written C
renderings of the C++; this directory makes the rendering mechanical, so
that it cannot drift from the sources.

Run: `run.sh` (the whole matrix, also part of
`verified/check.sh --tests`, which skips it with a message when VeriFast is
not installed). Tools: `install-tools.sh` (VeriFast 26.10 and its Rust
front end, under /home/flo/work/opentoit-sandbox-artifacts/annotated-cxx).
The tagged-integer equivalence checks use ESBMC. The UTF-8 validator uses
Frama-C/WP and Alt-Ergo. Install them with `verified/cxx/install-tools.sh esbmc framac`.
What a run writes (Clang's AST dumps, the 32-bit renderings, logs, the
mutants' copies) goes to a directory per checkout under `work/` there
(`ACXX_WORK`, env.sh), and a lock per tier serializes the runs of one
checkout (`lock` for the fast tier, `lock-slow` for the slow one; they do
not exclude each other, see "Two tiers"): the scratch directory was
shared, and two checkouts rendering at once
wrote the same AST dump twice ("2 definitions of toit::Instance::at_put").
A listing (`run.sh --list`) empties `ACXX_WORK/list` and prepares every
job's inputs there; its lock (`ACXX_WORK/lock-list`) lies beside that
directory, so two listings in one work directory wait for each other
(until branch fix/gate-mc-callee-race the lock lay inside the directory
the next listing deleted, so listings never excluded each other: in the
gate on 4b3d3b7fb the device check's listing deleted the inputs that
mc-callee-check.sh was compiling, and 1142 of 1825 inputs did not
compile). The gate parts that read their listing's inputs afterwards
list into a work directory of their own (`mc-callee/work`,
`device-mc/work`, `mc-rows/work`); `ACXX_WORK/list` is left to
mutation-check.sh and to manual runs, and a manual listing there during a
fast run's mutation check can still replace what it reads.
The checks run as parallel jobs: the LP64 proofs together with
`render.sh --check`, the ILP32 proofs and the mutants after it. A job
waiting for model-checker memory does not hold one of the `RUN_JOBS`
slots (at most `RUN_JOBS` jobs wait at once).

Disk: a fast-tier run needs about 8 GB of its work directory at peak
(measured 7.3 GB, 2026-11-24; RUN_JOBS=32) and leaves about 40 MB (logs,
`gen/`, the model-checker jobs' small directories). The bulk is Clang's
JSON ASTs: `render.sh` dumps every translation unit for both targets into
`scratch/` (1.6 GB, removed once the drift check passed), and each mutant
dumps the translation units of its sidecar from its changed tree
(90-550 MB, removed as soon as it is rendered; the rest of the mutant's
tree, about 5 MB of links and copies, when its verdict is out; its logs
stay in `logs/mutants/NAME/`). Without that clean-up a run left 73 GB.
`RUN_KEEP_MUTANTS=1` and `RUN_KEEP_SCRATCH=1` keep the trees for
debugging.

### Two tiers

The model-checker jobs (ESBMC and CBMC harnesses under `../harness/`,
started by `cpp_equivalence`, `ec618_cbmc` and `array_allocation` in
`run.sh`) range from a second to more than an hour and from 0.1 to more
than 36 GB, so the matrix has two tiers:

* the fast tier, `run.sh` (and `verified/check.sh --tests`): the
  renderings, the constant and layout checks, every VeriFast proof, the
  mutants, the Frama-C/WP loops, the EC618 SMT models
  (`heap/smt-models.sh`) and every model-checker job that is not
  listed in `model-check-jobs.sh`;
* the slow tier, `run.sh --slow` (and `verified/check.sh --slow`, which
  runs both): only the jobs listed by `slow` in `model-check-jobs.sh`. It
  has its own lock, but it must not run beside a fast run of the same
  checkout: about 55 wrappers prepare their inputs before `mc_select`
  picks the tier, so both tiers rewrite in place 139 input directories
  (`heap-quota-*`, `gc-ec618-*`, the scheduler and timer extractions,
  ...) that 165 fast-tier entries read (161 jobs, 2 findings, 2 mutants;
  opentoit-sandbox-artifacts/fix-gate-mc-callee-race/logs/
  fast-entries-reading-slow-rewritten.tsv). The gate runs the slow tier
  after the fast one (`cxx-slow` waits for `cxx`, since 4c30d9ba1); a
  manual `run.sh --slow` beside a fast run in the same checkout is still
  exposed. Checkouts do not share these directories.

Every model-checker job, in either tier, runs under a memory cap
(`ulimit -v`) and a timeout, and holds its cap from a memory budget shared
by all checkouts on the machine (`$ACXX_HOME/work/model-check-memory`)
while it runs: memory, not the core count, limits how many run at once.
Jobs waiting for memory queue first come, first served within their tier,
but a slow-tier run of one checkout cannot stall the gate of another:
fast jobs wait for no slow job beyond the slow floor, slow jobs beyond
the floor wait while any fast job waits, and the slow jobs together hold
at most `RUN_SLOW_BUDGET` (the budget less 16 GB), so the fast tier
always has 16 GB (a slow job larger than that runs when no other slow job
holds memory); and the gates cannot starve a slow run: within the slow
floor (`RUN_SLOW_FLOOR`, 12 GB) a slow job starts even while fast jobs
wait, and the fast jobs leave it room (`mem-pool.sh`; "The job spawner").
A job that has waited 30 s says on `run.sh`'s stderr what it waits for
and which rule holds it back, and again every 10 minutes. Stopping `run.sh` (TERM, INT) stops its model checkers.
A job prints one of `ok` (its expected verdict), `FAIL` (`property
violated`, or `error`), or `NOVERDICT` (out of time or memory, or killed
by a signal: nothing was proved or refuted). A no-verdict is never an
`ok`; `run.sh` exits with 1 when something failed, otherwise with 4 when
a job gave no verdict. Settings (environment, memory in GB): 
`RUN_MEM_BUDGET` (40), `RUN_SLOW_BUDGET` (24), `RUN_SLOW_FLOOR` (12), `RUN_FAST_MEM` (4; `fast_cap` raises it per job),
`RUN_FAST_TIMEOUT` (600 s), `RUN_SLOW_MEM` and `RUN_SLOW_TIMEOUT` (16,
7200 s: for a `slow` entry without its own), `RUN_MEM_SCALE` and
`RUN_TIME_SCALE` (scale every cap or timeout), `RUN_KNOWN_NOVERDICT=1`
(also run the jobs known not to finish), `RUN_MC=0` (skip the model
checkers, for VeriFast iterations). Each job's verdict, time and peak
memory (resident and virtual, of its process tree, sampled every second)
are appended to `$ACXX_WORK/logs/model-check-fast.tsv` or `-slow.tsv`.

A job is in the slow tier when its CPU time alone exceeds a quarter of
the fast tier's timeout (150 of 600 s; until 2026-11-28: more than 90 s of
wall time when measured). Since 2026-11-28 every timeout is CPU time
(`ulimit -t`), with a wall-clock bound of four times that
(`RUN_WALL_FACTOR`): load makes a run slower, and its CPU time larger too
("Load and the CPU-time cap" below: a CPU timeout on a loaded machine runs
once more with twice the time, as a RETRY); each
row of the timing tables records the load at the start, its peak while
the job ran and the job's CPU time (`load=`, `peakload=`, `cpu=` in the
detail column), and `verified/tools/mc_times.sh`
summarizes the tables per job (min, median, max). The
measurements below (2026-11-23, 32 cores shared with unrelated work,
up to six model-checker jobs at once, ESBMC 8.6.0) are the last record of
each job in the `.tsv` files; "Cap then" is the cap it ran under
(`model-check-jobs.sh` now gives each job about 1.5 times its peak
virtual size, and 4 times its time, at least 30 minutes, as its timeout).
Peaks are sampled once a second. A NOVERDICT row proved nothing: the
property was neither proved nor refuted at that cap or timeout.

| Job | Verdict | Time (s) | Peak resident (GB) | Peak virtual (GB) | Cap then (GB) | Note |
|---|---|---:|---:|---:|---:|---|
| allocate-task/ILP32 | PASS | 175 | 0.8 | 1.5 | 6 |  |
| allocate-task/LP64 | PASS | 306 | 1.4 | 2.0 | 6 |  |
| encoder-collections/LP64 | PASS | 128 | 1.6 | 2.4 | 6 |  |
| event-notifiers/LP64 | PASS | 156 | 1.3 | 2.0 | 6 |  |
| external-accounting-threads/ILP32 | PASS | 105 | 1.1 | 1.7 | 6 |  |
| external-accounting-threads/LP64 | PASS | 108 | 1.1 | 1.7 | 6 |  |
| external-blob-allocation/ILP32 | PASS | 97 | 0.7 | 1.4 | 6 |  |
| external-blob-allocation/LP64 | PASS | 481 | 1.2 | 1.9 | 6 |  |
| finalizer-queue/LP64 | PASS | 104 | 1.4 | 2.1 | 6 |  |
| free-list-selection/ILP32 | PASS | 1765 | 8.3 | 9.7 | 16 |  |
| gc-compaction-fix-roots/ILP32 | PASS | 234 | 0.9 | 1.5 | 6 |  |
| gc-compaction-fix-roots/LP64 | PASS | 1331 | 1.4 | 2.1 | 6 |  |
| gc-compaction-last-fit/LP64 | PASS | 274 | 1.1 | 1.7 | 6 |  |
| gc-compaction-overhang/ILP32 | PASS | 1429 | 2.5 | 3.2 | 6 |  |
| gc-ec618-reclaim/ILP32 | PASS | 126 | 1.2 | 1.5 | 3 |  |
| gc-ec618-stats/ILP32 | PASS | 84 | 0.6 | 0.7 | 3 |  |
| gc-external-finalizer-raw/LP64 | PASS | 236 | 2.4 | 3.1 | 6 |  |
| gc-external-finalizer-string_buffer/LP64 | PASS | 256 | 2.6 | 3.2 | 6 |  |
| gc-metadata-commit/LP64 | PASS | 797 | 0.4 | 1.0 | 6 |  |
| gc-metadata-layout-ec618/ILP32 | PASS | 503 | 0.4 | 1.1 | 6 |  |
| gc-metadata-layout-esp32/ILP32 | PASS | 1049 | 0.5 | 1.1 | 6 |  |
| gc-metadata-layout/ILP32 | PASS | 162 | 0.2 | 0.8 | 6 |  |
| gc-remembered-card/LP64 | PASS | 518 | 0.3 | 0.9 | 6 |  |
| gc-scavenge-alias/ILP32 | PASS | 165 | 0.9 | 1.5 | 6 |  |
| gc-scavenge-alias/LP64 | PASS | 557 | 1.2 | 1.8 | 6 |  |
| gc-scavenge-graph/ILP32 | PASS | 146 | 0.8 | 1.4 | 6 |  |
| gc-scavenge-graph/LP64 | PASS | 331 | 1.5 | 2.1 | 6 |  |
| gc-stack-shrink/ILP32 | PASS | 147 | 0.8 | 1.4 | 6 |  |
| gc-stack-shrink/LP64 | PASS | 452 | 1.4 | 2.1 | 6 |  |
| ipc-fixed-scalar/LP64 | PASS | 232 | 2.0 | 2.7 | 6 |  |
| ipc-byte-array-visit/LP64 | PASS | 301 | 13.1 | 14.6 | 16 |  |
| ipc-transferred-array/LP64 | PASS | 696 | 2.3 | 3.1 | 6 |  |
| monitor-scavenge-promoted/LP64 | PASS | 219 | 0.9 | 1.5 | 6 |  |
| monitor-scavenge-promotion_failed/LP64 | PASS | 123 | 0.7 | 1.3 | 6 |  |
| monitor-scavenge-young/LP64 | PASS | 117 | 0.7 | 1.3 | 6 |  |
| process-array-allocation/LP64 | PASS | 155 | 0.5 | 1.1 | 3 | 4 modes summed |
| scheduler-notify/ILP32 | PASS | 215 | 17.1 | 18.2 | 24 | fast tier since 2026-12-23 (one run per ready queue) |
| scheduler-spawn/ILP32 | PASS | 432 | 1.6 | 2.3 | 4 | 2026-11-24, wave 8 (refused announcement) |
| scheduler-spawn/LP64 | PASS | 1383 | 3.4 | 4.3 | 7 | 2026-11-24, wave 8 (refused announcement) |
| snapshot-image-layout/LP64 | PASS | 386 | 0.4 | 1.0 | 6 |  |
| task-all-fields/ILP32 | PASS | 172 | 0.9 | 1.5 | 6 |  |
| task-all-fields/LP64 | PASS | 256 | 1.2 | 2.0 | 6 |  |
| task-retry-fields/ILP32 | PASS | 319 | 1.0 | 1.7 | 6 |  |
| task-retry-fields/LP64 | PASS | 698 | 1.8 | 2.5 | 6 |  |
| task-transfer/LP64 | PASS | 490 | 1.0 | 1.7 | 6 |  |
| timer-delete/LP64 | PASS | 153 | 2.2 | 2.9 | 6 |  |
| timer-dispatch/LP64 | PASS | 203 | 4.8 | 5.6 | 6 |  |
| install-image-layout | RETIRED | — | — | — | 12 | 2026-11-28: the C++ image_layout_error is deleted; the layout check is the proven `toit_spec::v2::image::x_layout` (Verus, both widths; format note 24). Its last results: ILP32 PASS in 389 s, LP64 NOVERDICT after 1800 s |
| free-list-selection/LP64 | NOVERDICT | 3601 | 18.9 | 21.0 | 24 | timeout after 3600 s; at a 16 GB cap out of memory after 175 s |
| gc-compaction-overhang/LP64 | NOVERDICT | 7200 | 5.1 | 6.2 | 12 | timeout after 7200 s |
| gc-metadata-layout/LP64 | NOVERDICT | 10800 | 0.5 | 1.1 | 4 | timeout after 10800 s |
| gc-sweep-chunk/ILP32 | PASS | 478 | 1.4 | 2.0 | 6 | 2026-11-24, restructured (below); before: out of memory at 16 GB after 5192 s |
| gc-sweep-chunk/LP64 | PASS | about 4500 (CPU) | 3.3 | 3.9 | 6 | 2026-11-24, restructured (below), measured outside run.sh (a suspend distorted the wall clock); before: out of memory at 16 GB after 3457 s |
| gc-sweep-chunk-uncounted/ILP32 | ok (violation) | 240 | 1.4 | 2.0 | 4 | mutant |
| gc-sweep-chunk-no-sentinel/ILP32 | ok (violation) | 429 | 1.4 | 2.0 | 4 | mutant |
| gc-sweep-chunk-no-sentinel/LP64 | ok (violation) | 258 | 2.7 | 3.3 | 4 | mutant |
| gc-sweep-chunk-uncounted/LP64 | ok (violation) | 1456 | 3.1 | not recorded | 4 | mutant; 2026-11-28, same options, measured outside run.sh on a loaded machine; before: timeout after 600 s |

**No verdict.** These jobs still prove nothing; the results that cite
them hold on ILP32 only, and this README and `verified/core/TRUSTED.md`
say so where they cite them. `model-check-jobs.sh` lists them as known
not to finish (`RUN_KNOWN_NOVERDICT=1` runs them). What was tried on
2026-11-24 (each LP64, with the job's own unwinding bounds unless said):

* `gc-compaction-overhang/LP64` (TRUSTED.md's "overhang fixture"); ILP32
  passes (24 min). The planner writes the destination table and reads the
  mark bits through integer addresses, and the source address is the
  only symbolic input once the object size is fixed. Bitwuzla: out of time
  after 2 h (before); Boolector: out of time after 2 h; Bitwuzla in
  multi-property mode: 697 of 1079 claim instances in 80 min (up to 226 s
  each), stopped. A case split on the first object's size (one of the 15
  values; that harness variant is kept with the measurements, not here) did not help: one
  value alone gave no verdict in 1 h with Boolector (56 CPU-minutes) or
  45 CPU-minutes with Bitwuzla. Z3 was stopped after 17 CPU-minutes when the attempts ended.
* `gc-metadata-layout/LP64` (below, "`gc-metadata-layout` checks
  non-embedded GC setup"); ILP32 and the EC618 and ESP32 variants pass.
  Bitwuzla: out of time after 3 h at 0.5 GB (before). Multi-property
  Bitwuzla: 165 of 206 claims in 25 min, then the bounds check of the
  harness's own witness store into the metadata reservation
  (`check_card_write`) ran for more than an hour. That check needs the
  commit bounds as integers through a pointer-to-integer round trip of a
  64-bit symbolic address into a reservation of symbolic size. Restating
  the commit bound as a proved lemma (assert, then assume) did not finish
  in 2 h with Boolector, nor in multi-property mode with Bitwuzla (the
  accessor claim alone took 40 min). A second lemma, the commit address as the reservation's plus
  its offset, was not run to the end (Z3 and multi-property Bitwuzla were
  stopped when the attempts ended).
* `free-list-selection/LP64`; ILP32 passes (29 min, 8 GB). Three regions
  of symbolic 64-bit size, each its own allocation, inserted and one
  selected. Bitwuzla: out of time after 1 h at 24 GB (before);
  multi-property Bitwuzla: 1193 of 1498 claim instances in 1 h (60 to
  500 s each for the field accesses), out of time; Boolector: out of
  memory at 8 GB; allocating only the part of each region the code may
  touch (at most three words): out of memory at 8 GB with Boolector;
  unwinding bounds tightened to what the fixture needs (the undersized
  filler loops to 3, the first-fit walk to 4; 4732 instead of 8281
  assignments): out of time after 2 h with Bitwuzla and with Boolector.
  Multi-property Bitwuzla with the tightened bounds was not run. The VeriFast proof `free-list-search` (`heap/free_list.render`)
  proves `add_region` and `get_region` for any number of regions on both
  widths; this job is the bounded integration check on top of it.

What would work, as far as these attempts show: all three are bounded
fixtures whose cost comes from ESBMC resolving 64-bit addresses computed as
integers against every object (the same cause as core-entry and
gc-sweep-chunk, where removing those conversions or modelling the callee by
its proved contract was enough). The next step on the fixtures themselves
would be the same treatment: replace the integer-addressed metadata
accessors (`starts_for`, `mark_bits_for`, `cumulative_mark_bits_for`) by
models over the harness's own arrays, justified by `gc-metadata-access`
and the VeriFast table proofs, so that the planner, the setup check and the
region walk store through typed pointers. A scoping pilot found that a
Rust+Verus rewrite of the collector proves the young-generation copy for
heaps of any size without admits; the plan is to prove the collector that
way and retire these bounded fixtures, so no more solver time went into
them.

**Restructured (2026-11-24).** Jobs that had no verdict and now have one,
with what made them expensive and what changed. Times and peaks are run.sh's
own records (`model-check-*.tsv`), measured with other agents' matrices on
the machine:

* `core-entry` and `core-entry-checked` (`../harness/core_entry.cc`, both
  widths). Cause: `Interpreter::run_v2` and `v2_program_tables` clear the
  `toit_v2_context` and its `toit_v2_program` with `memset` before filling
  them. ESBMC's byte-wise memset turns every pointer field into a value
  rebuilt from bytes: an integer-to-pointer conversion, resolved against
  every object of the address space. That made 253 conversions on LP64
  (133 on ILP32) and a 106 MB SMT formula for a single claim; at 2.5 GB
  Bitwuzla, Boolector and CVC5 ran out of memory and Z3 failed (Bitwuzla
  had not finished with 36 GB before). Fixing all of the harness's
  nondeterministic choices (policy arities, table verification, task
  switch) still ran out of memory at 3 GB.
  Change: the harness replaces `memset` in `interpreter_v2.cc` (its only two
  calls) by a model of its footprint: it asserts that the call clears one
  whole record with 0, and overwrites exactly that record with arbitrary
  contents. That is an over-approximation of memset (zeros are among the
  arbitrary contents, and the footprint is the same), so the union covers
  the old claim: the same harness assertions over the same input space,
  now for every initial content of the records; ESBMC still checks the
  typed store (valid, aligned, in bounds). The formula is 1.3 MB.
  Verdicts: core-entry/LP64 457 properties in 10.6 s, peak 0.43 GB;
  core-entry-checked/LP64 458 in 11.6 s, 0.43 GB; core-entry/ILP32 459 in
  6.3 s, 0.36 GB; core-entry-checked/ILP32 460 in 6.3 s, 0.36 GB. All four
  are now in the fast tier. Mutants (`cpp_violation`, both widths, 3-4 s
  each, each must report its property violated): `core-entry-stale-epoch`
  passes a copy of the epoch instead of the live word ("the core observes
  this process's epoch and allocation window in place");
  `core-entry-trusted-table` and `core-entry-checked-trusted-table` admit an
  untrusted process to the verified loop with a table accepted only under
  the trusted rules ("untrusted execution uses only the admitted verified or
  checked loop"); `core-entry-no-exit-barrier` drops the remembered-set
  barrier after the core returns ("remember the stack of the task running
  when the core returns").
* `gc-sweep-chunk` (`../harness/gc_sweep_chunk.cc`, TRUSTED.md's
  three-card sweep fixture, both widths). Cause: the sweep addresses the
  heap through integers (`chunk->start()` plus card offsets), so ESBMC
  cannot see the word offset of a store and splits each word store into
  WORD_SIZE byte updates at a symbolic offset. On ILP32, 1560 of the 2578
  versions of the payload array came from `fill_unmarked_words`' loop
  (`sweep_empty_cards.h`). Bitwuzla ran out of memory at 16 GB on both
  widths; in multi-property mode it proved 370 of the 407 properties and
  then ran out of memory at 8 GB; a case split on the shape of the gaps
  (leading, trailing) left the formula as large (the mark bits stay
  symbolic). Change: (1) the harness replaces `fill_unmarked_words` by its
  contract, which Frama-C/WP proves on both widths for the same header
  (`gc-page-scan-wp`: `fill_unmarked_words_ensures`, `_ensures_2`,
  `_assigns`, with its run-time-error goals): the model asserts the
  contract's precondition for this fixture (`first <= 32`, 32 aligned
  words inside the payload) and stores whole words; (2) Boolector instead
  of Bitwuzla. With the model alone Bitwuzla still ran out of memory at
  3.5 GB; Boolector without the model gave no verdict in 1 h on ILP32,
  with it ILP32 took 8 min. The union covers the old claim: the same
  assertions over the same nondeterministic inputs; the filler loop's
  body is proved by WP instead of being executed here. Verdicts:
  ILP32 407 properties, 478 s, peak 1.41 GB; LP64 402 properties, about 75 CPU-minutes, peak 3.3 GB (virtual 3.9 GB), measured outside run.sh because the machine was suspended for about 6 h during the run (its wall clock read 25346 s). Mutants (each
  must report its property violated): `gc-sweep-chunk-uncounted` leaves a
  marked line after a gap out of the count ("count exactly the marked
  payload bytes"; ILP32 240 s, LP64 1456 s with the same options, 2026-11-28: no verdict within the fast tier's 600 s before, so it is a slow-tier job), `gc-sweep-chunk-no-sentinel`
  does not repair the chunk-end sentinel ("restore the sentinel and clear
  the consumed mark table"; ILP32 429 s, LP64 258 s).

The fast tier's model-checker jobs took up to about 90 s each when
measured with a few jobs at once; with the whole fast tier and other
work on the machine some took up to 314 s (gc-compaction-card-rank/LP64),
within the fast tier's 600 s timeout. Their peaks were below 2.3 GB,
except the five with a `fast_cap` (2.4 to 7.0 GB resident).

### The EC618 families' solver (branch fix/cadical-pin)

Two EC618 CBMC families, `gc-ec618-page-realloc_commit` and
`gc-ec618-thread-tags` (`ec618_solver_harness` in `run.sh`), and their
mutants (`mc-mutants/device.sh`) run CBMC with `--slice-formula
--external-sat-solver cadical`: CBMC writes the formula as a CNF file
into the job's input directory (its `TMPDIR`) and runs the SAT solver
CaDiCaL on it, instead of its built-in solver, which needs several times
the CPU time on these two (`gc-ec618-thread-tags/ILP32` ran out of
1200 s of CPU time without it; with it, 12 s; see below). The solver is
the one `verified/CADICAL-PIN` pins (2.1.2), located by
`verified/tools/cadical_pinned.sh` (`verified/README.md`, "The CaDiCaL
pin"): `ec618_solver` puts its directory first on CBMC's `PATH`. It is
required: when the locator fails, the job prints a `FAIL` line that names
the script and its message, and CBMC does not run; the options never
change (they are part of the mutants' ledger hashes, `mutant_hash`: with
other options a mutant's recorded kill no longer counts). A `--list` run
only records the command line and does not locate the solver.

Until 2026-12-20 the option was added only when a `cadical` happened to be
on the `PATH` (it came with the system's `lean` package until a system
update on 2026-12-19 removed it): the jobs then ran with the built-in
solver, the thread-tags job ran out of time, and the three slow
mutant pass mutants of the two families were stale in the ledger.

Which build of the solver runs does not change a verdict: whether the
formula is satisfiable is a property of the formula, the build (compiler,
flags) changes only how long the answer takes. The pin keeps the run times
the CPU-time limits were set for. Measured with the pinned solver
(2026-12-20, load 9 to 19 on the 32 cores): `gc-ec618-thread-tags/ILP32`
11.5 s and `gc-ec618-page-realloc_commit/ILP32` 59.5 s of CPU time, of
the fast tier's 600 s; the three mutants of the slow mutant pass, their
listed command lines run by hand (each killed: only its property fails),
`gc-ec618-page-realloc_commit-shrink-start` 79.1 s,
`gc-ec618-thread-tags-clear-owner` 11.1 s and
`gc-ec618-thread-tags-sample-unlocked` 7.8 s.

### Evidence at every gate run

Since 2026-11-28 every run of the matrix writes its evidence,
machine-readable, to `$ACXX_WORK/logs/evidence-TIER.txt`: the commit (with
`+changes` for a dirty tree), the drift check's result (`render`: how many
sidecars match their sources) and the drift self-tests, the constant
checks, the entries (positive and negative), the mutants (how many were
started, how many verdict lines killed them, survived or failed, gave no
verdict, and how many printed no verdict line at all) and the totals.
`verified/check.sh` copies it into its log directory (sections `cxx` and
`cxx-slow`); `verified/gate.sh` copies it next to its summary as
`cxx-evidence.txt` and prints it, and `tools/gate-commit.sh` prints it at
the end of the run (also into `commit.txt`), so a gate log under
`opentoit-sandbox-artifacts/gate-logs/<commit>/` always says what the
renderer's evidence was at that commit. What was already right is
unchanged: a mutant that is not killed is a `FAIL` line and fails `run.sh`
(exit status 1) and the gate. New: a mutant that was started but printed
no verdict line is a failure too, and the gate also fails when section
`cxx` passed but its evidence does not say `result=passed` with no
surviving mutant.

`slow-tier.sh [ILP32|LP64]` runs the slow tier of one word width as one
command (`run.sh --slow /ABI`, through the memory queue) and prints a
table of this run's jobs (verdict, wall time, peak resident and virtual
memory, cap) with the totals; ILP32 is the word width of every device (with
the hosts' 32 KB pages and branches: the jobs in the devices' page size
and branches are the ILP32-4k and ILP32-esp32 variants, "The device
configuration").

The renderings' constant checks are also compiled with each device's
compiler and flags by section `cxx-device` ("The device configuration",
below), which lists every device difference.

### The job spawner (branch mc/spawner-wait)

run.sh starts every check as a background job (`spawn`, `spawner.sh`)
and prints the jobs' outputs in order at the end (`spawn_collect`). Each
job writes its own record when it ends, `$JOBS/N.record` (its exit status
and how many verdict lines it printed; written to a temporary file and
renamed, so a record is complete or absent), and appends every check it
selects (`mc_select` for a model-checker job, `entry_run` for a VeriFast
entry) to `$JOBS/N.expect` before running it. A job's result is its
record's: its exit status is its failure count, as before. A job without a
record (its shell was killed, or a full disk) and a selected check without
a verdict line are FAIL lines that name the check (or the job's function
and first argument when it selected none) and its command line; a check
with more than one verdict line (the same check selected twice) is a FAIL.
The closing line, before `failures: ...`, says how many checks were
selected and how many have a verdict line, and how many jobs were spawned
and how many have a record:

    jobs: 432 jobs expected, 432 verdicts; 1516 jobs spawned, 1516 records

and the evidence gets the same counts (`spawned_jobs`,
`jobs_without_record`, `jobs_expected`, `jobs_with_verdict`,
`jobs_without_verdict`, `jobs_duplicate_verdicts`); the gate's second look
at the evidence requires the last three that count failures to be 0.

Before 2026-12-16 the result was `wait PID`'s status. The weekly slow run
of 2026-12-15 printed ten times `wait: pid N is not a child of this shell`
and `FAIL  job N  exited with 127 before a verdict`, although none of the
ten jobs had failed: eight were jobs of the fast tier (no output, exit
status 0), two had printed their `ok` line. bash keeps the status of an
ended background job until `wait` asks for it, but it discards it when it
forks a new child that gets the same PID (bash's `make_child`: "new
process, discard any saved status"); on a machine with heavy process churn
the PIDs wrapped around (`pid_max` 4194304; the run's job PIDs went from
4107018 to 770009 overnight), and run.sh's main shell forks several
children a second while `spawn` throttles (`jobs`, `find`, `wc`, `sleep`),
so some of them got the PIDs of jobs that had ended hours before their
turn in the ordered `wait` loop. A full disk alone cannot do that (the
status is in bash's memory); it can lose a job's output (its verdict
line) while the job exits with 0, which the old loop did not notice. The
self-test reproduces the recycled PID in a PID namespace of its own with
`pid_max` 1000.

The same run stopped for good in its last slow job: its PID was no longer
in the slow tier's memory queue (`$MC_MEMFILE.slow-queue` was empty while
it waited with nothing held: "0 of 40960 MB held ... waiting: 0 fast, 0
slow jobs"), so it was never first. The queue files are rewritten under
the lock (`live_pids`, and `grep -v ... > .new; mv` after an acquisition),
and a failed write on a full disk empties them. A fast job rejoined its
queue when its line was missing; a slow job now does too.

`spawner-self-test.sh` (section `spawner-self-test` of verified/check.sh
and the gate) runs planted jobs through `spawn` and `spawn_collect`: a
normal one, one reaped before (bash 5.3 still answers a second `wait`), one
whose PID is replaced by PID 1 (`wait` fails with 127: counted by its
record), a silent one (no check, no output), one with `NAME:PART` lines,
one killed before its verdict (no record: FAIL naming its check), one
killed without a check (FAIL naming its function), one that exits 0
without its line, one that exits 2 before its verdict, one with its own
FAIL line, and two with the same check; the totals and the closing line
must be right in a run of the good ones and in a run of all of them. Where
an unprivileged PID namespace with its own `pid_max` exists (Linux 6.14
and later), case `recycled` gives an ended job's PID to a command
substitution of the spawner's shell, as in the weekly run: `wait` fails
with 127, the record counts.

The memory pool (`mem-pool.sh`, sourced by run.sh; `mem_acquire`,
`mem_release`). Until 2026-12-20 a slow job was admitted only when the
fast queue was empty. On 2026-12-19 the gates and the fast tiers of other
checkouts kept that queue non-empty for 12 hours, and a detached slow run
made almost no progress. Now the slow job at the head of its queue starts
even while fast jobs wait when it is *within the floor*: the slow jobs then
hold at most `RUN_SLOW_FLOOR` (12 GB, at most the slow budget), or it is
the only slow job and at most the slow budget; the total must fit the
budget. While such a job waits for room, a fast job leaves its need free
(it starts only if the memory held plus its own need fit in the budget
less that need; a fast job still starts when nothing holds memory, so
nothing deadlocks). The slow jobs' needs are in `$MC_MEMFILE.slow-need`
(lines `PID MB`). A waiting slow job beyond the floor reserves nothing (the
fast jobs would wait for it and it for them, until a running slow job
ended); it waits as before for an empty fast queue and the slow budget.
So the fast tier keeps at least the budget less the slow budget, the total
never exceeds the budget, and a slow run always advances. The waiting
message names the rule that holds a job back (an earlier job of its tier,
the budget, the slow floor's reserve, the waiting fast jobs, the slow
budget). The formats of the older files are unchanged, so run.sh copies of
other checkouts that predate the floor still share the pool (their slow
jobs wait for an empty fast queue, as before). A line counts only while
its PID runs the same interpreter binary as the shell that reads the pool
(`/proc/PID/exe`; not the name: `/proc/PID/comm` is cut at 15 characters
and is the script's name for a script run through its shebang): after
the reboot of 2026-12-19 the pool files listed jobs of the last boot, whose
PIDs a new process could get and keep "live" for ever; a start time in the
lines would have made them unreadable to the older copies (to which a line
`PID START` is a dead process). `pool-self-test.sh` (section
`pool-self-test` of verified/check.sh and the gate) runs planted jobs in a
pool of its own: a slow job within the floor starts while a fast job
waits, one beyond it waits and reserves nothing (the fast job starts, then
it), a fast job that fits the budget waits for a waiting slow job's need,
a slow job of 20 GB starts alone while a fast job waits and one of 26 GB
(above the slow budget) waits for the fast queue, every job ends, stale
lines (a `sleep` process's PID, a dead PID) neither hold memory nor block
a queue and are dropped, a job shell run through its shebang with a name
longer than 15 characters counts as live and its memory against the
budget, and the reservations never exceed the budget.

### Mutation coverage (branch proofs/mutation-coverage)

A check with no mutant is weaker evidence than it looks: two audits found
blind ones (a byte snapshot that missed writes, "The device ABI"; ILP32
jobs that did not model the device, "The model-checker jobs"). Since this
branch the matrix requires a mutant of everything it proves, and says so
in its evidence:

* `mutation-check.sh` (run by the fast tier at the end, with its
  self-tests; `verified/tools/mutation_coverage.toit`) reads what
  `run.sh --list` lists (the listing, and beside it each model-checker
  mutant's harness, file, property and change, `mutants.tsv`, and the
  VeriFast entries and mutants, `verifast.tsv`), the harnesses and the
  sidecars, and requires
  * a mutant of every model-checker family (a job name without its
    configuration), in every configuration class it runs in: 64 (LP64), 32
    (the hosts' ILP32), device (ILP32-4k, ILP32-abi, ILP32-esp32, FreeRTOS,
    EC618); known no-verdict jobs aside. A mutant belongs to the family
    whose job has its harness, configuration and options (the -I
    directories aside; else the family of that harness and configuration
    whose defines are the mutant's or a subset of them): a mutant that runs
    with other options than its family's fails the check;
  * a mutant of every property group of a harness (one of any of its
    families). The granularity: a group is the prefix of an assertion
    message, an identifier, a colon and a blank, as the harnesses already
    name the clauses (`oom_clean: `, `ro_kept: `, `not_oom: `,
    `trace_readonly: `, `P3: `); a harness's unprefixed messages are one
    group, `main`, except in the harnesses declared `fine` in the coverage
    file (the quota, floor and mailbox harnesses), where each message is
    its own group. ESBMC's own checks (overflow, bounds, pointers,
    unwinding) are no group. A mutant targets a group by the property it
    must violate (`cpp_violation`'s PROPERTY);
  * a proof mutant (a `mutant`/`device_mutant` whose pattern is not
    DRIFT, PASS or RENDER:) of every VeriFast rendering;
  * or a line of `mutation-coverage.txt` that says why not (a missing
    line fails, and so does one that names no gap).
  It also reports, as an inventory (the report file,
  `$ACXX_WORK/logs/mutation-coverage-report.tsv`): the rendered functions
  with a contract that no mutant's change touches, and how many top-level
  ensures conjuncts a killed mutant's first error points at (the LP64
  verdict lines' positions in the committed renderings). Its self-tests: a
  family's only mutant removed, a rendering's mutants removed, a stale
  entry, an entry naming nothing, a missing group entry, an unattributable
  mutant: each must fail. `run.sh --list` itself fails when a selected
  model-checker check is not listed (a mutant whose text does not apply
  once, inputs that can't be prepared: a checkout without the EC618 SDK or
  the Toit packages can't be listed); a planted mutant whose text occurs
  more than once tests that. The VeriFast mutants are listed as written; one
  that does not apply fails only when it runs (`mutant.sh`).
* A model-checker mutant that changes nothing in its job (the mutated text
  is compiled out by the job's options, or is a comment) fails before the
  checker runs: every run of a mutant (`cpp_violation`, and `device_mutant`
  of `mc-mutants/device.sh`, ESBMC and CBMC) compares its preprocessed input
  with the unmutated job's (`mutant_changes`; `RUN_MUTANT_INPUTS=1 run.sh --list`
  does it for all, the slow tiers' too, and records the answers in
  `mutant-inputs.tsv` beside the listing; such a mutant is then not listed,
  so the listing fails). A family whose preparation expects the mutated
  source gives the unmutated one its own (`MUTANT_PREPARE_PLAIN`). The
  self-test (`mutation-check.sh`) plants a mutant of a comment of each kind
  (`RUN_PLANTED_MUTANT`).
* The evidence file gains `mutation_check=passed`, the totals
  (`mutation_families`, `_with_mutants`, `mutation_groups`, `_guarded`,
  `mutation_renderings`, `_with_mutants`, the contracts and conjuncts) and
  one line per family: its harness, its harness's groups and how many are
  guarded, its mutants, its configuration classes and those of its
  mutants (`mutation_family NAME harness=H groups=G guarded=K mutants=N
  configs=... mutant_configs=...`).
* The mutants of the model-checker families that had none are in
  `mc-mutants/AREA.sh` (sourced by run.sh after its helpers), one file per
  area; the VeriFast ones next to their entries in run.sh.
* Tiers. The fast tier (the gate) runs the mutants of the families behind
  the sandbox's claims: the quotas, the mailbox, the floor and the start
  check, the parsing of images and messages, the primitives' clause groups
  (retry rule, read-only clause, never-OOM), the core entry, the loader and
  verifier glue, the heap quota's allocators (alloc.sh's first families).
  The slow tier's **mutant pass** (`run.sh --slow-mutants`, which runs it
  alone; `run.sh --slow` runs it too) holds the mutants of the collector
  glue (`gc1.sh`, `gc2.sh`), the devices' allocators (`device.sh`) and the
  other allocator families (alloc.sh sets `MUTANT_PASS=slow-mutants` for
  them); a mutant with a `slow` entry is in the slow tier as before. **Run
  the slow mutant pass before the integration branch advances over a
  change of the collector glue or the allocators, and at least weekly**,
  then `mutation-check.sh --record` and commit the ledger.
* The ledger. Every model-checker mutant's verdict goes to the checkout's
  ledger, `$ACXX_WORK/logs/mutant-ledger.tsv` (run.sh `mutant_record`: the
  mutant, its tier, the hash of its current text, the date, the result).
  The hash (`mutant_hash`, and the same computation in
  mutation_coverage.toit) covers the harness and the harness files it
  includes, the property, the change (FROM, TO) and the options other than
  -I. `mutation-check.sh` fails when a mutant has no killed run of its
  current text in that ledger or the committed one, `mutant-ledger.tsv`
  (`mutation-check.sh --record` copies the kills there, one line per
  mutant: its latest killed run): a mutant listed but never run, or not
  run since its harness or change changed, fails the gate. The fast tier's
  mutants are recorded by the run that checks them; those of the slow tier
  and the mutant pass come from the committed ledger. The evidence lists
  every mutant's tier, its last run and result, and whether that run was of
  its current text (`mutation_mutant NAME/ABI tier=... last=... result=...
  hash=current|stale|never`). The VeriFast mutants run in every fast tier
  (their verdict lines are in the same run); the mutant modes of
  process-array-allocation (its own verdict tool) too.
* `RUN_MC_SLOT_DIR` lets several filtered runs (each with its own
  `ACXX_WORK`) share one `RUN_MC_JOBS` bound; `PREFETCH_JOBS` (else
  `RUN_JOBS`) bounds the Clang dumps one render starts at once.

The inventory at the branch's base (b510f486f, the same granularity;
opentoit-sandbox-artifacts/mutation-coverage/baseline): 37 of 228
families had a mutant, 28 configuration classes of those 37 had none,
41 of 284 property groups were guarded (among the 243 others 11 clause
groups: double_to_int64 P2 and P3, event_notifiers not_oom and ro_kept,
smi_product P2 and P4, task_transfer ro_kept, timer_arm not_oom and
ro_kept, timer_create ro_kept, timer_init ro_kept), 81 of 89 VeriFast
entries' files had a proof mutant, 263 of 683 rendered contracts were
touched by one. Now: 227 of 228 families (snapshot-reach listed), no
configuration gap, 262 of 287 groups (25 listed with their reasons), 86
of 89 files (the three hand-written lemma and model files listed), 282 of
683 contracts; about 1,000 new model-checker mutant jobs (eight areas),
20 new VeriFast mutants.

What the mutants found (each a check that passed whatever the code did,
now fixed in the harness; the real code passes every strengthened job):

* timer_delete.cc, timer_arm.cc, event_notifiers.cc gave the process's
  null object as an extern word, which ESBMC models as an invalid object
  or another object's address, never a heap reference:
  `CXXV_NOT_OOM_OR_NULL` held for every result, so the not_oom property
  (CONTRACTS.toml [never_oom] a_esbmc) was never checked in those
  families' jobs (the exact result each asserts still excluded an
  out-of-memory error). The null object is now the word or a heap
  reference.
* mailbox_removal.cc and mailbox_delivery.cc checked writes after the
  unlock only: a removal that unlinks the head, or a delivery that admits
  and charges, before taking the mailbox lock (a race with concurrent
  senders) verified. Both now compare the queue and the counters at the
  acquisition with those before the call.
* sandbox_start.cc counted the process mutex's acquisitions only: the
  restart damper read after its lock scope closed went unseen. Its clock
  stub (the damper read's argument) now asserts the read under the mutex.

Cost (2026-12-03, RUN_JOBS=8 RUN_MC_JOBS=2, the machine shared): the fast
tier took 9,254 s of wall time (1 h 18 min before the branch, at
ecf647769); its new model-checker mutants about 650 jobs. The slow
tier's mutant pass, 291 jobs, took 4,524 s (with them in the fast tier,
the fast tier would take about 13,800 s). Its CPU per job: mostly 1 to
60 s; the largest of the fast tier's new ones 101 to 133 s.

### How a mutant's verdict is decided (branch mc/mutant-robust)

A model-checker mutant (`cpp_violation`, `device_mutant` with ESBMC) is
killed when ESBMC, on that run, prints a counterexample whose violated
property is exactly the mutant's PROPERTY; a finding (`cpp_finding`) is
decided the same way. `mc-verdict.sh` (`mc_expected_violation`) decides it.

What ESBMC prints. Without `--multi-property`, ESBMC 8.6 solves one
formula for all claims, takes the one model the solver returns, and prints
its trace up to the first claim, in program order, that this model
violates (`Violated property:`). The solver is deterministic: a fixed input
gives the same model (each of the two mutants below gave the same first
violation in the gate and in two reruns), but any change of the formula
can change the model, and with it the property printed first when a
mutation makes several assertions fail. At e188dc158 a merge that added a
global to `src/heap_roots.h` (`CALLABLE_FINALIZER_NODE_BYTES`; 5 more VCCs,
nothing the two harnesses run) turned two killed mutants into "another
property is violated": `ipc-byte-array-visit-misses-last-transfer/LP64`
(first: visit_block's "an out-of-line block: ..."; the expected main
assertion fails on the same trace) and `not-oom-event-notifiers/ILP32`
(below).

The result table. ESBMC 8.6 prints a table of every claim after the trace.
Its rows in this mode (ESBMC v8.6 `bmct::record_violated_properties`,
`goto_symext::claim`): FAILED is a claim whose guarded condition (path
guard implies condition) is not true in that one model, or cannot be
evaluated ("an unevaluatable condition renders as violated"): further
violations on the same trace (an assertion does not stop the symbolic
execution); PASSED is a claim the simplifier discharged during symbolic
execution; NOT CHECKED is a claim that holds in that model (decided
nothing). The table is not used for a verdict: a FAILED row carries no
trace of its own, an unevaluated condition counts as FAILED, and a row
says nothing about checks that fail earlier on the trace.

The recheck. When the first violation is another assertion of the
harness (its location under `../harness/` or the inputs run.sh prepares
under `$ACXX_WORK`, not the mutated copies of src/ there), the same command line runs once more without the
claims of the harness assertions shown violated so far (`mc-recheck.sh`:
ESBMC `--show-claims` lists the claims, `--show-claims --no-assertions`
those of ESBMC's own checks; the recheck passes `--claim N` for every claim
except the dropped user assertions). ESBMC's checks (overflow, bounds,
pointers, alignment, unwinding) and every other assertion stay; a claim
`--claim` does not select is dropped, never assumed. The mutant is killed
when a recheck's first violation is PROPERTY; at most `RUN_RECHECKS` (3)
rechecks. Why this is sound: a dropped assertion only observes (ESBMC
does not assume an assertion after checking it, so dropping it leaves the
executions as they were); the counterexample is ESBMC's, on that run, to
exactly PROPERTY, and no kept check (in particular no undefined behaviour
ESBMC detects) fails before it on that trace. What it admits: the trace
may pass a dropped harness assertion that failed, also one in a stub that
checks what the code under test hands it (a callee's precondition, such
as "pages: only the heap's pages are freed") and then goes on with its
modelled behaviour; the line names every dropped assertion. That is the
per-claim meaning of `--multi-property` (an exemption list of such
assertions would be the next strengthening; none is needed for the two
mutants here). A first violation in the sources, a library model, or a
check ESBMC adds during symbolic execution (dereference, alignment,
unwinding) is not rechecked (the mutant fails as before); one of ESBMC's
claims at a harness location (an overflow) is refused by mc-recheck.sh
(two front-end runs, no solver run); a job run with `--multi-property`
(gc2.sh) prints one block per violated claim and is killed by PROPERTY in
any of them, as before; a recheck in which PROPERTY holds
fails the mutant ("without the harness assertions it violates first ...
the expected property holds"); a recheck without a verdict is a
NOVERDICT. The `ok` line says `(recheck N; first without: ...)` and the
usage of each run; the recheck's log is `LOG.recheckN` (with `LOG.claims.*`
and `LOG.drop`), its timing row `NAME/ABI#recheckN` (it is no job of its
own in the configuration counts). `--multi-property` would decide every
claim separately (hundreds per harness: 2,049 in event_notifiers.cc with
the library's); the recheck costs one listing and one solver run, and
only for a mutant whose first violation is another harness assertion
(two of about 1,000 mutants at e188dc158: 15 s for not-oom-event-notifiers;
176 s for ipc-byte-array-visit-misses-last-transfer/LP64, whose first run
takes 410 to 550 s). The ledger hash of a mutant is unchanged.

`mc-verdict-self-test.sh` (section `mc-verdict-self-test` of
`verified/check.sh --tests` and of the gate) runs ESBMC on a planted
harness with two properties (`tests/mc_verdict_selftest.c`): a mutation
that violates both is killed whichever comes first (directly, or by one
recheck); one that violates only the other property is not; an overflow
before the expected property, at first or in the recheck, is not dropped;
two other properties first take two rechecks (the drops accumulate); an
assertion outside the harness files, or in a mutated copy of the sources,
is never dropped. With `RUN_RECHECKS=0` the cases that need a recheck
fail, as they must.

`not-oom-event-notifiers/ILP32` (scheduler.sh) runs with
`-DCXXV_HEAP_NULL` (the null object always a heap reference). Under that
option the unmutated harness itself has a spurious violation of "return
the specified error or program null" (at 526b2ee75 and e188dc158 alike): on
a registration path ESBMC places the static `null_words` at address 67, so
the error word 71 (MALLOC_FAILED's) converted to a pointer in the harness
is `&null_words[1]`, while the same integer converted in the primitive is
an invalid object, and the two compare unequal. The family's job (the null
object the extern word or a heap reference) verifies, and the unmutated
harness under `-DCXXV_HEAP_NULL` without that one assertion verifies every
other claim (2,048 of 2,049), not_oom included; the mutant's recheck shows
not_oom violated on an unregistration path. Until e188dc158 the solver's
model happened to violate not_oom first.

### Load and the CPU-time cap (branch mc/mutant-robust)

The fast tier's 600 s cap is CPU time, on the assumption that load makes a
job slower but not costlier. On this machine (16 cores, two hardware
threads each) that does not hold: from the fast tier's rows of 2026-12-04
to 12-10 (about 6,000 rows of jobs above 30 s), a job's CPU time over its
fastest run in that window averages 1.10 at a load below 8, 1.14 at 8 to
16, 1.37 at 16 to 24, 1.57 at 24 to 32 and 1.64 above 32 (a thread that
shares its core, lower clocks under all-core load, shared caches and
memory bandwidth). For one input it varied more: the e188dc158 input of
`ipc-byte-array-visit-misses-last-transfer/LP64` solved in 386, 472 and
522 s in three runs at loads of 24 to 39, and
`finalizer-header/ILP32` took 3.7 s of CPU at a load of 9 and ran out of
6 s at a load of 20.

At e188dc158 the fast tier gave two CPU timeouts, `gc-rebuild-empty/LP64` (a job removed on 2026-12-26)
(728 s of CPU at a load of 25; 89 to 264 s in the gates before) and
`task-transfer-always-detach/LP64` (725 s; 183 to 373 s before). Both are
mostly the formula's doing: the merge added five VCCs to them (the header
global of the previous section) and the solver's path changed. Side by
side at the same load, 526b2ee75's inputs against e188dc158's:
`task-transfer-always-detach/LP64` 110 s against 357 s of solver time
(and 499 s for the same e188dc158 input under a load rising to 39),
`gc-rebuild-empty/LP64` (removed on 2026-12-26) 112 s against no verdict in 1,800 s of CPU time (three times the cap), and
`ipc-byte-array-visit-misses-last-transfer/LP64` 158 s (load 14) against
386 to 522 s. The extra VCCs come from the dynamic initialization of
`CALLABLE_FINALIZER_NODE_BYTES` (a `static const word` whose initializer
ESBMC evaluates at run time, with its overflow checks; declared
`constexpr` it gives the same formula); nothing the jobs observe changed,
but the solver's path did; the retry would not have rescued
`gc-rebuild-empty/LP64` (no verdict in 1,800 s, a job removed on 2026-12-26).

The fix at the source: the constant is now an enumerator (`enum : word {
CALLABLE_FINALIZER_NODE_BYTES = ... }`), whose value Clang computes and
ESBMC takes as a constant: no initializer, no claims. Every job's formula
is 526b2ee75's again (the same symex and VCC counts: event_notifiers.cc
2050 assignments and 1050 VCCs, gc-rebuild-empty/LP64 7103 and 5560,
task-transfer-always-detach/LP64 5186 and 1724), and side by side at the
same load: `gc-rebuild-empty/LP64` (removed on 2026-12-26) 105.8 s against 526b2ee75's 105.7 s,
`task-transfer-always-detach/LP64` 76 s of solver time against 147 s, and
the ipc mutant 197 s against 158 s (its earlier 526b2ee75 run; the
e188dc158 input took 386 to 522 s). The counts match but the formulas
are not identical (the merge's other header changes, a virtual destructor
and a declaration, stay): the ipc mutant's first violation is still
visit_block's, and the recheck kills it (184 s). The value is unchanged (32 on 32-bit
targets; a static_assert against the old expression compiled with the
host flags at -m64 and -m32).

A guard (run.sh): every ESBMC job's VCC count is recorded
(`/logs/vcc-counts-TIER.tsv`, with the commit), and the end of a
run prints NOTE lines when counts differ from the last run in the same
work directory: how many jobs changed, grouped by the change (a header
global shows as the same small increase in many jobs that do not extract
the changed code), with up to ten examples; the evidence gets
`vcc_count_changes`. Never a failure: a harness change moves its own
counts too.

What changed (mc_run): a CPU timeout on a loaded machine (the load at the
start, or its peak while the job ran, at least `RUN_RETRY_LOAD`, default
the physical cores) runs once more with `RUN_RETRY_SCALE` (2) times the
CPU time; the output has a `RETRY` line, the verdict line of the second
run ends with "after a RETRY: ..." and the first run's log is `LOG.first`;
a second timeout is a NOVERDICT as before; the evidence counts the RETRY
lines (`lines_retry`; `RUN_RETRY=0` turns it off). The measured CPU time
(`cpu=` in the timing tables) now leaves out the memory sampler, a waited
child that the measurement counted (10 to 17 % of a long job's), the peak
load is recorded (`peakload=`), and the hard CPU limit (the cap plus 30 s)
is in force: it was set before the soft one, which the shell refuses, so
only the soft limit had been.

## The rendering: generated, not hand-written

Decision: **a mechanical translator**, `verified/tools/cxx_render.toit`. For
every function a sidecar (`*.render`) names, it reads Clang's JSON AST of
the real source (`clang-ast.sh`, the build's standard and defines), prints
it as C by the fixed rules below, and weaves in the annotations of the
sidecar. A sidecar holds, per function, a copy of its C++ text with the
VeriFast annotations (`//@ ...`, `/*@ ... @*/`) inserted between
statements, exactly as they would be written in place:

```cpp
@render src/messaging.cc toit::MessageEncoder::encode_array
bool MessageEncoder::encode_array(Array* object, word from, word to)
//@ requires encoder(self, ?ids) &*& self->nesting_ |-> ?n &*& ... &*& [?f]heap(?objs, ?H) &*& ...;
//@ ensures encoder(self, ids) &*& self->nesting_ |-> n &*& [f]heap(objs, H);
{
  if (from < 0 || from > to || to > object->length()) return false;
  write_uint8(TAG_ARRAY);
  write_cardinal(to - from);
  for (word i = from; i < to; i++)
  //@ invariant encoder(self, ids) &*& self->nesting_ |-> n &*& [f]heap(objs, H) &*& from <= i &*& to <= o_len(H(object));
  {
    if (!encode_any(object->at(i))) return false;
  }
  return true;
}
```

The copy is compared **token by token** (comments and whitespace aside) with
the function in the current sources; any difference is a drift error that
names the file, line and token. An annotation is anchored at the token that
follows it. The generated C (`*.gen.c`, committed for review, and the
32-bit one under the artifacts directory) is what VeriFast verifies;
`render.sh --check` fails when it is not what the sources and sidecars give.

What else is checked mechanically, so that the C means what the C++ means:

* **Constants.** Every constant a rendering uses is in one table,
  `model/constants.h`. For every place of use the translator writes a
  `static_assert` that the C++ constant, looked up where the code uses it
  (a struct derived from the class, for an unqualified name), has the
  table's value and type (`*.gen.constants.cc`); `constants-check.sh`
  compiles them for x86_64 and i686 (80 checks today). The same headers
  are the reference of verified/layout_check.cc for the Rust side, so the
  two models' layouts are tied to one source. A wrong value fails (the
  error indices of `FAIL` were found that way).
* **Overloads.** One C name is one C++ function: the translator records the
  canonical parameter types of every call and definition of a C name
  across all units and fails on two (`@overloaded` puts the types into the
  name).
* **Both widths.** The rendering is made again from the i686 AST (the
  implicit conversions differ: `int` is a word there) and verified with
  `-target ILP32`.
* **Drift self-tests.** `run.sh` changes a rendered function in a copy of
  the source only (a bound off by one, a strict comparison made non-strict)
  and requires the drift error.

The rules (all in the translator's header; anything else is an error, the
tool never guesses):

| C++ | C rendering |
|---|---|
| `T C::m(args)`, `this` | `T C_m(C *self, args)`, `self`; field `f` of `this` is `self->f` |
| static member, constructor, destructor | `C_m(args)`, `C_ctor(C *self, ...)`, `C_dtor(C *self)` |
| `obj->m(a)` on static class C | `C_m(obj, a)`; `obj.m(a)` is `C_m(&obj, a)` |
| `C::N`; unqualified `N` in class C | `C_N`; `C_N` if in the table, else `N` (checked at the place of use) |
| implicit conversion | a cast, except lvalue-to-rvalue, no-op, decay, derived-to-base (all classes are one opaque struct) and an integer literal's conversion; to bool is `!= 0`; nullptr is `0` |
| `T&` parameter / `const T&` | `T *` (argument by address, use `(*p)`) / `T` |
| local of a `@raii` class | destructor call at every exit from its scope |
| `return e;` followed by annotations | `{ T r = e; annotations; destructors; return r; }` |
| local whose address is taken | declared at the start of its block, initialized in place |
| discarded `std::atomic<uword>::operator+=` or `operator-=` | A single atomic addition or subtraction on the selected counter. The proof contracts create or consume the charge for the exact byte count. |
| release `ASSERT(c)` (`while (false && (c)) {}`) | a comment (never evaluated) |
| `while (auto p = expression)` with a pointer condition variable | A fresh local is initialized and tested at the start of each iteration. A null pointer exits the loop before the body runs. |
| a reference spelled in a macro | named by its declaring class (Clang's declaration ids) |
| `@render ... trusted` | the prototype and contract only; the body is still compared with the source |
| `@render ... checked-by=JOB` | as `trusted`, for a function whose contract the model-checker job JOB of run.sh proves against its body (both widths; run.sh fails when there is no such job) |
| `@device TARGET` (a sidecar) | every function rendered from the AST of that firmware configuration ("The device configuration") |
| nested class `A::B` | struct `A_B`, members `A_B_m`, constructor `A_B_ctor`; an unqualified constant of an enclosing class is `A_N` (checked as `A::N`) |
| `a = C(x)` with the implicit assignment operator (Clang's `isImplicit`) | `{ C tmp; C_ctor(&tmp, x); (a).f = tmp.f; ... }`: member-wise, what the implicit copy and move assignments do |
| `@expand-typedef T` | the typedef written as the type it stands for on the rendering's target (`uhalf_word`: unsigned int on LP64, unsigned short on ILP32) |
| Copy or move construction of a `Method` value | A C struct copy. Both ABI checks require a trivially copyable, standard-layout native type with its bytecode pointer at offset zero and the size of one pointer. |
| Subtraction of two unsigned-byte pointers | Subtraction of `char *` values with the same addresses. The spawn-method proof requires both pointers to belong to the same bytecode image and the difference to fit the result type. |
| a default argument (`CXXDefaultArgExpr`) | its value written out; literals only (the expression is spelled in the callee's file) |
| a call of an `@overloaded` member | named by the declared parameter types of the member it refers to (in its class or out of line), not by the argument types (which differ per target: a literal is `int` = `word` on ILP32) |
| `@render ... truncating` | an implicit word-to-int conversion is VeriFast's truncating cast (the modular conversion GCC and Clang define and C++20 standardizes); only for code that checks the round trip (the int arguments of ARGS). Also uword-to-word and uint64-to-int64 (the decoder's cardinals: `word length = read_cardinal()`, checked for the sign and against what is left), and uword-to-int (wave 4: decode_rpc_request_external's `*id = read_cardinal()`). For CRC, explicit casts between `int64` and `uint64` are modular, as is a `uint64` left shift by a literal in [0, 63]. For the process random generator, unsigned 64-bit addition also wraps modulo 2^64. Unsigned word subtraction wraps at the target word width in the scavenger’s address tests, as does unsigned word addition for the biased metadata addresses. Other shift counts retain the usual proof obligations. VeriFast knows nothing of the value of such a cast by itself; `truncate_signed_id` (model/truncate.gh, wave 4, proved with Z3) gives it for a value in the target's range |
| `switch (c) { case V: ... default: ... }` | written as is: the labels (values from the constant table), a label's statement and the statements up to the next label, fall-through, `break` |
| `a op= b` whose computation type is not a's (`cursor_ += sizeof(uint32)`: an unsigned long sum for a word) | `a = (A)((C)a op b)`: the conversions C++ makes, written; `a` must be a variable or a field chain (evaluated twice) |
| `@modular-arguments C::C` | the implicit integral conversion of a constructor argument to an unsigned parameter is VeriFast's truncating cast (the modular conversion C++ defines; HeapTagScope's custom tags are negative numbers in a uword) |
| Clang's `__size_t` (the type of sizeof) | `size_t` |
| `do S while (false)` (a macro's statement wrapper: INT64_VALUE_OR_WRONG_TYPE of ARGS) | `{ S }`; an error when a break or continue of S would leave the do |
| `@render ... truncating`, an explicit `static_cast` narrowing a signed integer (`static_cast<time_t>(int64)` on a 32-bit time_t; Clang's NoOp over an IntegralCast for a typedef) | VeriFast's truncating cast (for code that checks the round trip) |
| an object of a struct spelled with its tag (`struct tm tm;`, a C header's struct) | `struct tm tm; tm_ctor(&tm);` (the constructor named by the tag) |
| an embedded class object initialized by a constructor | calls that constructor on the field address in C++ initialization order |
| `type=A\|B` on a method template | selects the unique instantiated signature matching one alternative for the current target, including ABI-specific integer spellings |
| `@static-member C::field` | a reference to the enclosing class’s static storage uses the sidecar’s C global after checking the Clang declaration identity and storage class |
| a default member initializer (Clang's `CXXDefaultInitExpr`, wave 5: the decoder's `size_ = INT_MAX`, `status_ = DECODE_SUCCESS`) | `self->f = value;` written from the AST's values, never from source text (the expression is spelled in the class, another file): integer and boolean literals, null, enumerators of the constant table (checked in the class's scope); anything else is an error |
| a delegating constructor (`C(a) : C(a, K) {}`, wave 5) | the target constructor called on `self`: `C_ctor__T1_T2(self, a, K);` |
| an out-of-line constructor `C::C` (wave 5) | found although it is named like its class (the lookup took it for the class) |
| a loop whose body has no braces, with an invariant (wave 5: `for (...) deallocate();`) | the annotation anchored at the body's first token is the invariant, written before the added `{` |
| a lambda `[&]() -> R { body }` (wave 6: the closures of `v2_allocate`) | `struct F_lambdaK { T v; ... };` (F the enclosing function's C name, K its lambda's position) and `R F_lambdaK_call(struct F_lambdaK *closure)` with the body, a capture `v` being `closure->v`; where it is created, a local `struct F_lambdaK closureK;` (start of the block) gets the values (`closureK.v = v;`, just before the statement) and the lambda is `&closureK`. A capture by reference becomes a copy of the value, which is the same because the translator checks: the lambda only reads its captures (every use an lvalue-to-rvalue conversion), has no parameters, is not `mutable`, captures no `this` and no objects by copy; it is an argument of a call (it does not outlive the statement); the enclosing function never takes a captured variable's address or binds a reference to it, and the creating statement does not assign it. Annotations inside the lambda are its function's (the contract at its body's `{`) |
| `T* v = new (std::nothrow) T(args);` (the `_new` of src/top.h; wave 6) | `T *v = T_new_nothrow(); if (v != 0) { T_ctor...(v, args); }` (the allocation a function the sidecar declares); the arguments evaluated after a successful allocation (C++17's order; C++11 leaves it open), so they must not assign anything (checked); only as a local's initializer |
| `delete p` (not an array) | `T_delete(p)` for p's static class (destructor and deallocation: a contract the sidecar declares) |
| a non-virtual base-class constructor | Calls the selected base constructor on the sidecar's receiver representation, forwarding the constructor arguments with their conversions. The base body can be rendered, as in the callback node hierarchy. |
| a local that hides another (a nested block's `encoder`; VeriFast rejects hiding) | renamed with a suffix (`encoder_1`), references by the declaration's id; annotations use the rendered name |
| a call through a function-pointer local or parameter (`entry(process, args)`) | the C call through the pointer (its contract is the function type's) |
| a default member initializer `-N` | written out |
| `@render ... truncating`, a uint64 `-` or `*` whose right operand is an explicit cast (wave 10: Utils::wrapping_sub, wrapping_mul, wrapping_negate) | VeriFast's truncating operator (modulo 2^64, as C++ defines unsigned arithmetic); other uint64 differences and products stay checked |
| `@render ... truncating`, an explicit `static_cast<uint64>` of a word (wave 10: smi_unsigned_shift_right) | the modular conversion, as for an int64 |
| `@nested-type NAME OUTER::NAME` (wave 10: `Bytes ot(other);` in String::MutableBytes, where Clang's AST spells the type `Bytes`) | the type spelled NAME is the struct `OUTER_NAME` (its constructor `OUTER_NAME_ctor`, its members `OUTER_NAME_m`); the second word must end in `::NAME`; only in the sidecar that names it |
| a function template instance taking a closure (`@render FILE f lambda=ENCLOSING[#K]`) | the instance whose closure parameter has that lambda's type, as one C function `f__F_lambdaK`; the closure parameter is a pointer to the caller's struct (checked: the instance only calls it, `f()` being `F_lambdaK_call(f)`, so no copy escapes); the sidecar holds one copy of the template's text per instance |
| a member of `List<uint16>` (wave 12: the class bits table) | `List_uint16_m(&list, ...)`, the type `List_uint16` (like `List<uint8>`'s BytecodeList); the projections are the sidecar's |
| `@render ... truncating`, an int64 `>>` by a run-time count (wave 12: large_integer_shift_right) | `asr_int64(x, n)`, which the sidecar defines as the floor division without a shift of a negative value (as the `>>=` by a literal above; GCC's and Clang's arithmetic shift) and whose contract makes VeriFast check the count in [0, 63]; x evaluated once |
| `goto L;` and `L: S` (wave 12: smi_add) | written as is (`L: ;` then S: C before C23 allows no label on a declaration); a goto out of a scope with a destructor or in a macro is an error; in a function with a goto no local reuses a name (VeriFast takes a later one for one that hides it) |
| `auto v = bit_cast<T>(x);` (wave 12: float_to_raw) | the local is a T: Clang's spelling of its type is bit_cast's return type `typename std::enable_if<..., T>::type`, its desugared type T |
| `T a[] = { e0, ..., en };` of a scalar T with every element given (wave 12: string_from_rune) | `T a[n+1] = { e0, ..., en };` (C's initializer); the elements must have no side effects (no assignment, no call: C leaves their order unspecified, C++ evaluates them left to right) |
| `@render ... truncating`, an explicit `static_cast<char>` of an int (wave 12) | the modular conversion (char joined the signed targets of the narrowing rule above) |
| `@render ... truncating`, an implicit conversion of an int or a word to uint16, an explicit `static_cast<uint8>` of a char (wave 12: String::compute_hash_code_for) | the modular conversions C++ defines for unsigned targets |

Each rule added after the pilot has a self-test in `tests/rules.cc` and
`tests/rules.render` (rendered, compared with the committed
`rules.gen.c`, constants checked, verified on both widths).

### The other route: VeriFast's C++ front end in place

Tried (probes `probes/cxx_shim.cpp`, `cxx_shim2.cpp`). Routing the
integer-pointer conversions of `objects.h` through two functions is not
enough:

* the front end rejects **every pointer cast**, not only
  `reinterpret_cast`: `static_cast<uword*>(void*)` and C casts too ("Expression
  of kind 'CXXStaticCastExpr' / 'CStyleCastExpr' is not supported"); only
  integral `static_cast` passes. So one shim function per target pointer
  type (`uword*`, `Object**`, `uint8*`, `HeapObject*`, ...), and objects.h
  has 50 `reinterpret_cast`s and 12 pointer `static_cast`s to replace;
* a **template** shim (`template <T> T* vm_word_to_ptr(uword)`) does not
  parse: a contract cannot mention `T`;
* `static const` members (132 in objects.h) are **globals**, not constants
  ("No matching points-to chunk: ulong_integer(Object::HEAP_TAG, _)"); so are
  `static constexpr` ones;
* every member function needs `[_]C_bases_constructed(this)`: VeriFast
  models construction, and VM objects are never constructed;
* ghost casts to typedef'd pointer types do not parse (`(uword *)p`; only
  `(unsigned long *)p`).

In place, `objects.h` would need: `vm_ptr_to_word(const void*)` and one
`vm_word_to_X(uword)` per pointer type, used by every accessor instead of
the casts (bodies hidden from VeriFast under `#ifdef __VERIFAST__`); every
`static const` turned into an enumerator or a macro, or given a ghost
points-to fact; contracts carrying `[_]X_bases_constructed(this)` (from the
heap predicate); and the standard headers replaced (the pilot's `shim/`).
That is a rewrite of the header's idiom, with the risk in the C++ that
behaviour changes, for no more assurance than the generated rendering
gives. Not proposed; reporting the front end's missing casts upstream is.

## Status

`run.sh`: 66 sidecars (one the translator's self-test), 591 `@render`
functions (`metrics.sh`; the contract-only functions and the closures
among them were not recounted), proved for LP64 and ILP32;
reverted-bug and contract mutants, including an ILP32-only check, and
2 drift tests. Measured 2026-11-23 and -24 on fresh work directories
(32 cores shared with other work and with a slow-tier job): the fast
tier 1211 checks ok, 0 FAIL, 0 NOVERDICT, in 1954 s and 1986 s wall.
140 VeriFast proofs, median 0.8 s, 90th percentile 15 s. The long ones
(LP64 / ILP32) are utf16-to-8 (705 / 219 s; 420 s LP64 alone),
time_info (98 / 58 s), local_epoch (85 / 45 s), ffi (31 / 91 s), the
decoder (18 / 80 s) and the encoder (6 / 17 s). Earlier claims of 40 s
wall for the matrix and 0.1-4 s per proof were not reproduced.
utf16-to-8 and its mutants are the fast tier's critical path. Since wave 7
the model covers blobs up to 2^62 - 1 and class ids up to 2^31 on LP64
(every smi header on ILP32), and 25 primitives prove the retry
obligation (`oom_clean`, "The retry obligation"). After the merge of wave
7 (2026-11-24, fresh work directory, the main checkout's matrix running
at the same time): the fast tier 1215 checks ok, 0 FAIL, 0 NOVERDICT, in
1484 s wall (mutant ffi-allocate-string-unbounded added after that run,
checked on its own). Wave 8 (2026-11-24): 68 sidecars, 596 `@render`
functions (`metrics.sh`: the loader's error-root check, the integer
readers, two translator self-tests), 30 primitives prove the retry
obligation (`oom_clean` or `oom_unchanged`). Fresh work directory
(2026-11-24, the machine shared with other checkouts' matrices and
slow-tier jobs): the fast tier 1265 checks ok, 0 FAIL, 0 NOVERDICT, in
4303 s wall. Wave 9 (2026-11-24): 71 sidecars, 619 `@render` functions
(`metrics.sh`: the signed readers, the byte-array and float writers,
byte_array_at_put and byte_array_is_raw_bytes,
five translator self-tests), 37 primitives prove the retry obligation.
Fresh work directory (2026-11-24, the machine shared with other
checkouts' gate runs): the fast tier 1313 checks ok, 0 FAIL, 0 NOVERDICT,
in 2832 s wall, 61 MB left in the work directory. Wave 10 (2026-11-24):
77 sidecars, 669 `@render` functions (`metrics.sh`: string_at, the
allocating, string, float and integer primitives behind the Rust ports,
three translator self-tests), 63 primitives prove the retry obligation,
the C++ behind 44 of the 106 ports is VeriFast-proved. Fresh work
directory (2026-11-24, the machine shared with other checkouts' runs):
the fast tier 1363 checks ok, 0 FAIL, 0 NOVERDICT, in 1384 s wall, 62 MB
left in the work directory. Wave 12 (2026-11-25): 83 sidecars, 701
`@render` functions (`metrics.sh`: the install-time check of the builtin
classes, the bitwise and additive integer primitives, the raw float
conversions, string_from_rune, the blob primitives string_length,
json_skip_whitespace, blob_hash_code and hash_simple_json_string, six
translator
self-tests), 77 primitives prove the retry obligation, the C++ behind 62
of the 106 ports is VeriFast-proved, and the ESBMC harness
install_image_checks.cc checks the native install-time checks.
Fresh work directory (2026-11-25, RUN_JOBS=8, after the merge of
wip/collector-proofs at 5497a73c): the fast tier 1413 checks ok, 0 FAIL, 0
NOVERDICT, in 3474 s wall, 62 MB left in the work directory. Branch ipc/prove-assumptions (2026-11-28): 82 sidecars, 698 `@render`
functions (the message format: the encoder's constructor, finish and
writers, the decoder's header and table readers, the sender's; the
disposal description retired), no message assumption left; the fast tier
1433 checks ok, 0 FAIL, 0 NOVERDICT, in 9132 s wall (RUN_JOBS=12, the
machine shared with other checkouts' runs). Lines:
`metrics.sh` (C++ = the
rendered functions' lines; annotations among them; then the hand-written C
and annotations of the verbatim sections: trusted prototypes, predicates,
lemmas).

| Unit (sidecar) | Functions | Status | Assumptions | C++ / annot. / trusted C / annot. | Self-test |
|---|---|---|---|---|---|
| Object model (`model/objects.render`) | Process::program/on_program_heap, program_image_size, FlashAllocation::size_no_assets and Header::size, Program::root/class_id, Object::unmark, is_smi, is_heap_object, Smi::from/value/cast, HeapObject::cast/_raw/_raw_at (2)/_at/_word_at/_half_word_at/header/class_id/class_tag/has_class_tag, Instance::_offset_from/at/cast, Array::_offset_from/length/at/cast, String::_internal_length/content_on_heap/_external_length/_external_address/as_external/_as_utf8bytes/cast, String::Bytes (ctor, address, length), ByteArray::raw_length/has_external_address/external_tag/_offset_from/content (2)/_external_address/as_external (2)/cast (2), ByteArray::Bytes and ConstBytes (ctor, address, length), Double/LargeInteger::cast, LargeInteger::value/_initialize/_set_value, HeapObject::_int64_at/_int64_at_put, is_instance/array/byte_array/double/string/large_integer | verified | `Double::value` (contract only); `unsigned_cast` (a template: identity on `uint8*`); the heap predicate is the allocator/GC invariant (bridge `heap`): strings and byte arrays with internal or external content, an external byte array owning its bytes only when tagged RawByteTag | 422 / 486 / 73 / 936 | drift tests; the encoder's and byte_content's mutants exercise it |
| Spawn method (`prims/spawn_method.render`) | spawn_method, Process::spawn_method/group, ProcessGroup::v2_methods, Method::is_valid/header_bcp, Program::is_format2/absolute_bci_from_bcp, V2MethodTable::index_of_entry/entry_of | exact result for either image format, terminating binary search with in-bounds packed-record reads | loader supplies the image bytes, a valid method position and the sorted table for a format-2 lookup. The two const bytecode-list accessors and the trivial Method copy are checked against native types. | 54 / 50 / 9 / 61 | nonshrinking search interval, missing entry reported as zero, wrong format tag, wrong legacy sentinel |
| Finalizers (`prims/finalizers.render`) | add_finalizer, remove_finalizer, ObjectHeap::add_callable_finalizer/prepend_callable_finalizer/remove_callable_finalizer, all four callback-node constructors, the three finalizer nodes’ roots_do methods and RootCallback::do_root, HeapObject::has_active_finalizer/set_has_active_finalizer/clear_has_active_finalizer, _set_header, has_forwarding_address, forwarding_address | VeriFast checks argument decoding, the exact outcome on each path, the original argument slots, and the effect on the object header and callback registrations. Reading a forwarded header observes its destination. | VeriFast assumes successful allocation supplies fresh storage of the requested dynamic type, and assumes native deletion releases a detached node. VeriFast proves the ownership transfer on insertion and checks a hand-specialized removal loop for every finite queue. ESBMC compares the modeled link updates with native prepend on symbolic endpoints. The native unlink method and the removal proof body adapted to native types emit identical code in the two Clang -O1 checks. The header writes and preservation of the VM heap are verified separately. The shared process, program and heap contracts apply. | 120 / 96 / 33 / 160 | removes the read-only or instance guard, reverses the duplicate check, requests an ordinary callback for a weak map, changes the allocation error, skips the forwarding pointer, drops either header write, sets the wrong bit, allocates the wrong node kind, stores the key as the callback, overwrites the tail of a nonempty queue, skips tail repair on removal, reverses the removal key test |
| Blob decoding (`blob/byte_content.render`) | Object::byte_content (the recursive 5-argument one, the 4-argument one, the Blob one), Blob ctor, HeapObject::can_be_toit_finalized | verified: a successful result lies in the content of ONE live string or byte array (internal, or raw external: never a proxy's struct), a string for STRINGS_ONLY; recursion depth bounded by MAX_BYTE_CONTENT_DEPTH; heap read-only | the loaded image supplies a table of tagged class IDs that agree with its heap objects | 79 / 43 / 1 / 28 | 357d1127 (#3373): without the depth limit the recursive call fails at `depth + 1 <= 8`; without the slice's `to <= length`: the pointer leaves the blob |
| MutableBlob decoding (`blob/mutable_byte_content.render`) | Object::mutable_byte_content (5-argument, 4-argument, MutableBlob), MutableBlob ctor; model: Instance::at_put (with the heap update), HeapObject::_at_put, on_program_heap, heap growth and blob hole lemmas | verified: a successful result lies in the content of ONE live byte array (internal or raw external) outside the program heap; the heap only grows (the copy-on-write branch allocates, copies the immutable content with a legal memcpy and stores the new backing and `true`); recursion bounded | the allocator (`Process::allocate_byte_array`: a fresh byte array of the asked length outside the program heap, nothing else changed), `Process::on_program_heap` (an address range: `in_program_heap`), the true object is a heap object, the write barrier (card table outside the model), the error roots | 76 / 54 / 4 / 2 | 357d1127 reverted here too: the recursive call; without the program-heap check: `in_program_heap == false`; without the external tag check (both decoders): `blob_ok` |
| Message encoder (`encoder/`) | the constructor (size pass, TISON and IPC write passes), encode, encode_any (all branches), encode_array, encode_list, encode_map, encode_copy (inline, out-of-line copy with its malloc and terminator), encode_byte_array (transfer, deduplication), reserve_external, finish (the header), fits, is_too_large, size, total_size, encoding_for_size, encoding_tison, the writers write_uint8/cardinal/bytes/block/uint32/uint64, messaging_encoding_offset, TisonEncoder::encode and payload_size, NestingTracker ctor/dtor; the cardinal's byte bound (`cardinal.c`, Z3) | verified: memory safety (reads inside objects, blob copies inside the blob found by the proven byte_content, writes inside the buffer the constructor was given: each writer checks its room, the table and the header are written inside the message, since branch ipc/prove-assumptions; the tables copied_/transferred_ written below MESSAGING_ENCODING_MAX_EXTERNALS), no overflow or lossy conversion on either width (cursor_ + external_bytes_ stays below the limit plus ENC_SLACK = 32), heap read-only | none (`two_pass_room` removed by branch ipc/prove-assumptions, "The message format"); contract only: `Process::policy`, `PrimitivePolicy::restricts_messaging`, HeapTagScope, `bit_cast`; since branch core/string-content-2 the malloced copies are owned (`eblocks`) and a write pass that succeeds has written a message of the format with blocks of the right size, all written ("What a message holds"); the effective type of the words written with memcpy (`words_typed`: C11 6.5p6, for which VeriFast has no rule) | 391 / 398 / 56 / 194 | f708ad5d: count (underflow at `to - from`), read past the backing (loop bound), map past the backing; the 32-bit size fix weakened in encode_copy and in the transfer (the size bound fails; on ILP32 the sum overflows); one reservation too many (the table bound fails); the terminator read from the content (memcpy past the blob); the room checks of write_uint8, write_bytes and the table, the constructor's header room, finish without its buffer check; encoder-string-unterminated, -string-no-extra, -copy-short, -table-length, -block-tag |
| Message decoder (`decoder/`) | TisonDecoder::decode (tison_decode's untrusted input), MessageDecoder::decode (IPC: the all-blocks-taken check), read_header and the IPC constructors, read_block, decode_any (the switch, every tag), decode_string, decode_byte_array (both inline: copies; out of line: IPC blocks), decode_array, decode_map, decode_double, decode_large_integer, decode_integer (wave 4: canonical integers), decode_external_data and decode_rpc_request_external (wave 4: the external message handlers; the data handed out is an out-of-line block of the message or a malloced copy, `ext_data`), read_uint8/cardinal/cardinal_64/uint32/uint64, register_external, success, decoding_tison, overflown, remaining, externals_count, mark_malformed, mark_allocation_failed, NestingTracker; the digits' bound (`model/radix.c`, Z3); model: Array::at_put, Instance::at_put(Smi*), Smi::zero, the allocator's contracts | verified: for any input bytes (TISON; IPC: any encoding of any header) every read is inside the input (past the end the readers return 0), the cursor stays below the length + 16 on both widths, every length is checked against what is left before the copy or the allocation of that size (`length <= cap - c`, asserted), the recursion is bounded (64), a cardinal fits 64 bits and a length the word, integers are canonical (a large integer only outside the smi range: the allocator contract requires it), the externals table is written below its bound (the FATAL), a string or byte array made around a block has the block's size and only written bytes ("What a message holds"), the heap only grows (new objects; the new array's elements, the new list's two fields and the map's fields written; a map's backing is a list wrapping the array, as in maps made by Toit code), a success is a good reference and TISON consumed its input exactly; a failure leaves a well-formed heap | TISON and IPC: none beyond the model, the allocator and the message's header and table (`msg_head`, from the mailbox model; the IPC assumptions were removed by branch ipc/prove-assumptions, "The message format"); contract only: the allocator (CONTRACTS.toml, C++-only contracts), `bit_cast`, `fail`, `Array::max_length_in_process` | 642 / 871 / 73 / 964 | decoder-block-kind, decoder-block-table-length and the negative_*.c twins of `external-string`; seventeen checks taken out, each rejected on both widths unless noted: the length checks before the inline string and byte-array copies, before the array and map allocations, the nesting limit (#3362), the fixed-size readers' bound (read_uint64; read_uint8 in the header), read_cardinal_64's size check (#3362) and digit check (wave 3), read_cardinal's word check (ILP32 only: dead on LP64), the two smi magnitude checks and decode_integer's smi range check, decode_external_data's two inline length checks (wave 4), the externals table bound; the header's two checks, read_block's table bound and length check, decode's and the external decoders' block count checks (branch ipc/prove-assumptions) |
| Receive path (`decoder/`, wave 5: the ownership of the out-of-line blocks) | the primitives task_receive_message, main_arguments, spawn_arguments (every path: finalizer to run, no message, monitor notification, system message decoded / allocation failure / malformed / allocation of the result array failed / since branch fix/receive-quota the receipt refused by the heap quota, for now or for good); MessageDecoder's three constructors (default member initializers; the two IPC ones read the header), allocation_failed, malformed_input, register_external_allocations, remove_disposing_finalizers, deallocate (frees the blocks of the table); SystemMessage's destructor, free_data_and_externals, free_data_but_keep_externals, data/type/gid/pid; the decoder's out-of-line branches, read_block, register_external and mark_allocation_failed with ownership | verified: no leak and no double free of a message's buffer and blocks on every path. The message (`msg_whole`) owns its buffer and the blocks of its table; read_block hands out block j of the table (checked against its length), a decoder for a process lends it to the object it allocates (`lends_block`: the VM finalizer frees it), keeps it when the allocation fails; on a failure remove_disposing_finalizers takes every lent block back (the message is whole again: retried or deleted), on a success every block was lent (decode checks that every block was taken) and only the buffer is freed; deallocate frees each block of the table once. The primitive heap contract up to finalizer bits (`grows_class`: classes and lengths kept). Since wave 8: a result the retry protocol retries (`oom_error`) leaves the mailbox (its first message queued and whole) or the arguments slot unchanged; since branch proofs/receive-retry: `oom_clean` (every object of the heap before the call unchanged after an error result: every decode function writes only the objects it allocates, `forall(objs, (same_obj)(H, H2))`, and remove_disposing_finalizers clears only the finalizer bits of objects the decoder allocated, `lent`, and since branch core/alloc-union (on this line since integration round 5) ends with the heap of before the decode, `heap(old, H)`); since branch fix/receive-quota the receipt's admission to the heap quota (`register_external_allocations`, before `dec_finish`, the blocks still lent): refused for now (`EXTERNALS_NO_ROOM`) the blocks are given back and the result is `ALLOCATION_FAILED` with the message or arguments unchanged (`oom_clean`, the mailbox or slot unchanged), refused for good (`EXTERNALS_NEVER_FIT`) the message is dropped or the arguments freed like a malformed one, with a result that is not an out-of-memory error (null, `QUOTA_EXCEEDED`) | the GC's `gc_owns` (CONTRACTS.toml; the six IPC assumptions were removed by branch ipc/prove-assumptions); contract only: the mailbox and the arguments slots of a process (`mailbox`, `queued`, `dying`, `main_args`, `spawn_args`: a queued system message owns a message, `msg_whole`: its buffer with the header and table, and the table's blocks, its type, gid and pid are smis), that the GC frees nothing of an object whose finalizer bit is clear (05159afd fixed the dying heap), the allocator's external string and byte array (`decoder/external_blocks.h`: the new object external over exactly the block, a byte array tagged `RawByteTag`, by reading of src/heap.cc; `HeapObject::clear_has_active_finalizer` itself is proved since branch core/alloc-union, on this line since integration round 5), that malloc's result is named by its address (`model/c_malloc.h`), `Process::adopt_external_allocations` (accounting; it replaced register_external_allocation in branch fix/receive-quota, the count unchanged; its body: the ESBMC job heap-quota-receive-admitted), callback root validity, virtual callback dispatch, native node deletion, ObjectNotifier | (in the decoder's row) | receive-malformed-delivered and arguments-malformed-delivered (the 05159afd fix taken out: `st != MALFORMED` fails), receive-no-give-back, receive-give-back-bound (one finalizer bit left), arguments-drop-leak, receive-success-free-all (blocks freed under the objects), decoder-unregistered-block, deallocate-double-free, deallocate-leak, receive-oom-drops-message, arguments-oom-drops-slot, spawn-arguments-oom-drops-slot, decoder-writes-decoded; branch fix/receive-quota: receive-admission-no-give-back (a refusal that keeps the finalizers: `dec_back`), receive-admission-drops-message (a refusal that drops the message: `oom_error`), receive-never-fit-oom (a drop reported as out of memory: `oom_error`) |
| The Rust/C++ boundary (`ffi/interpreter_v2.render`, wave 6; stack growth since wave 1, formerly `grow/`) | toit_v2_grow_stack, Stack::v2_copy_to, Stack::v2_set_records; toit_v2_allocate_instance and toit_v2_allocate_double with their lambdas and the two instances of `v2_allocate` (closure rules); toit_v2_try_allocate_large_integer, _double, _array, _string, _byte_array; toit_v2_current_stack, ObjectHeap::task, Task::stack and Task::set_stack; toit_v2_primitive and v2_primitive_failed (the retry protocol), Primitive::unmark_from_error; v2_process | verified against both sides of CONTRACTS.toml's gc_grow_stack, gc_allocate_instance, gc_allocate_double, gc_call_primitive and allocator_* (contract_check.toit compares every conjunct): the VM state at a GC point is `vm(p, v, n)` (stack object, header fields, bytes, heap, epoch count), the GC's guarantee `gc_equiv`; at most three v2_gc calls per allocation or primitive call, two of which collect (the third only reports the failure; the loop bounds), so an unchanged epoch word means nothing moved (the core keeps its views on that); a primitive runs only with its table arity on its frame's slots, the retry re-reads the current stack after each GC; the results are the allocator's objects (`alloc_post`) or the primitive's completion (`prim_done`) with the status and word the core gets | **three named assumptions** (`gc_equiv_trans`, `stack_copy_equiv`: the `stack` bridge as a lemma, `prim_retry`: a call that failed for want of memory has no visible effect, classified per primitive since wave 7, "The retry obligation"); contract only: Scheduler::gc (at most one collection, `gc_equiv` or nothing), the allocator (the model's, plus Process::allocate_string(word)), allocate_stack, the policy table (`PrimitivePolicy::at`: an entry's arity is what its function reads), the primitives (function type `Primitive_Entry`: prim_out, at most PRIM_EPOCHS task switches, an out-of-memory failure leaves the stack alone), v2_validate (debug aid), the write barrier | 332 / 322 / 35 / 374 | grow-stack-unbounded, grow-stack-word-range; ffi-primitive-arity (the arity check: the primitive's precondition fails), ffi-primitive-stale-stack (the stack read before the GC: the arguments' address is not the current stack's), ffi-primitive-retries and ffi-allocate-retries (a loop bound: more collections than the epoch accounting allows); wave 7: ffi-allocate-string-bound (wave 6's check back: its conversion of a length above INTPTR_MAX fails) and ffi-allocate-string-unbounded (lengths up to INTPTR_MAX let through: the allocator's blob bound fails), and no length precondition on the string and byte-array entry points any more |
| Array initialization (`ffi/array_init.render`) | `Array::_initialize_no_write_barrier`, both slot writers and the length setter | from uninitialized storage, sets the length and initializes every slot to the supplied filler | allocation of the fresh object and its header | see metrics.sh | skip the last slot |
| The external handlers' sender side (`sender/external_send.render`, wave 6) | ExternalSystemMessageHandler::send_ (data and encoder), reply_rpc; the encoder they use: the three constructors, the destructor, take_buffer, finish, encode_bytes_external, encode_external_data, encode_rpc_reply_external, reserve_external, write_uint8/cardinal/bytes/block, size, buffer_size, externals_count, messaging_encoding_offset, encoding_for_size/tison; SystemMessage's constructor from an encoder (with its base class) and free_data_but_keep_externals | verified: the encoded buffer is freed once or handed over inside the message, the caller's data goes to the receiver with a sent message (for a non-zero length a malloced block; for length 0 an inline empty byte array is sent, without a block, and non-null data is freed; null data of a non-zero length is refused before anything is encoded, `MESSAGE_INVALID_DATA`), is freed on a failure with free_on_failure and stays the caller's otherwise, on every path (no message allocated, no receiver, quota); every write lies in the buffer (the writers check their room; the header and the table in the message) and the write pass fits the buffer the size pass measured (exact byte counts: `card_len`, `reply_size`; finish succeeds except for data the format cannot hold, a length at the size limit or an exception above the inline limit, where both passes fail and nothing is sent); since branch core/string-content-2 the message handed over is one the decoder can take (`msg_whole`, "What a message holds"); memory safety, no overflow, both widths | contract only: the scheduler's send_message (queues the message, or deletes it with free_on_failure, or gives it back), the message's allocation and deletion (only without a buffer: its references are the caller's), the process and VM accessors, strnlen; the embedder's data (`ext_data`; include/toit/toit.h): null, or for a non-zero `length` a malloced block of at least `length` bytes, written, or for length 0 a malloced block of any size; an external handler's encoder transfers nothing (neuter: `requires false`) | 249 / 363 / 69 / 388 | sender-block-tag, sender-encoder-owns-buffer (the fix reverted; since branch ipc/prove-assumptions the write-pass constructor's flag), sender-block-length, sender-free-callers-data, sender-delete-with-buffer, sender-empty-as-block (an empty message as a block), sender-null-data-accepted and sender-reply-null-data-accepted (the refusal of null data removed), sender-empty-freed-on-failure (empty data freed although the caller keeps it) |
| Primitive `string_write_to_byte_array` (`prims/`) | the primitive with the ARGS/FAIL expansion (Blob and MutableBlob decoding by the proven byte_content / mutable_byte_content, word arguments), Blob/MutableBlob constructors and accessors | verified: the primitive heap contract in VeriFast terms (the heap only grows, objects keep class, length and external address), the copy inside the two contents (source: a string or byte array; destination: a writable byte array outside the program heap; the source range survives the destination's copy-on-write), legal memmove, and the retry rule (`oom_unchanged`, wave 8: an out-of-memory error leaves every old object unchanged) | the loader's error_roots_ok (the `process` predicate) | 15 / 60 / 4 / 21 | af4ba7ab: memcpy fails at its precondition; verifies with the two byte arrays assumed distinct; string-write-oom-after-copy |
| Primitive `time_info` (`prims/time_info.render`, wave 4) | the primitive with the ARGS expansion (int64 and bool), floor_div, floor_mod, is_leap_year, days_from_civil, weekday_from_days, utc_fields, os_localtime, equivalent_year, local_fields, Smi::is_valid32; model: Array::at_put(Smi*) | verified: for every int64 timestamp no signed overflow and no lossy conversion (coarse bounds of every step, lemmas per step so that the proof sees bounds, not division equations), every stored field a smi, the primitive heap contract; not the correctness of the dates | the C library's `localtime_r` (fields in their C11 ranges), memset of the struct, the implicit constructors (do nothing), `Process::false_object`, `fail` (UNREACHABLE) | 135 / 72 / 32 / 109 | the red-team round 4 overflow reverted (`days * SECONDS_PER_DAY` underflows); local_fields without its year check (the shift overflows); the primitive without its year check (not a smi; on ILP32 the conversion to word) |
| Primitive bitmap `byte_zap` (`prims/byte_zap.render`) | the primitive with the ARGS expansion (MutableBlob by the proven decoder; the int argument with its round-trip check, `truncating`), MutableBlob ctor and accessors | verified: the primitive heap contract, the memset covers exactly the destination's range in a writable byte array, a smi result, the retry rule (`oom_unchanged`, wave 8) | the shared argument-error proof, the loader's error_roots_ok | 12 / 30 / 4 / 2 | one byte past the end: the memset fails; byte-zap-oom-after-copy |
| Integer argument failure (`prims/argument_error.render`) | `Primitive::return_not_a_smi` | exact tagged error for a large integer or another VM value; preserves the heap | object model | 8 / 7 / 1 / 14 | return the type error for a large integer |
| Primitive `byte_array_is_valid_string_content` | Blob and integer arguments, range check and validator call | the validator receives a readable slice; the heap and argument slots are preserved; the result is a live heap reference or a tagged error | boolean roots | 13 / 34 / 7 / 6 | omit the upper bound |
| Process IDs (`prims/process_ids.render`) | two primitives, ID assignment and three accessors | exact current and boot IDs, permanent exhaustion at the representable limit | live process ID, VM singleton and scheduler lock | 26 / 16 / 10 / 17 | restart after exhaustion, weaken upper bound, change current ID, change absent boot ID |
| Heap limits (`heap/limits.render`) | Chunk::size, Space::size, combined byte count, growth and cap, limit installation, promotion flag, external allocation check and status | Space::size terminates and sums every chunk’s end minus start, preserving the list and its bounds. The calling code computes the post-GC limit and remaining capacity for all word-sized readings, including a combined size above the signed or unsigned word range. A request must have a nonnegative size that fits the remaining capacity. | The allocator supplies stable finite lists ending at their own anchors, ordered chunk bounds, and a combined size that fits a word. The external reading uses the atomic accounting checked below | 77 / 68 / 15 / 58 | count half of each chunk, count the old space twice, overflow in addition or doubling, omitted cap, exact fit, promotion at equality, negative request, inverted status |
| Heap chunk iterator (`verified/cxx/harness/chunk_iterator.cc`) | the native `ChunkList` const iterator used by `Space::size` and mutable iterator used by the young-space scan | the empty list stops at its own anchor, dereferencing a nonempty cursor recovers its chunk, and advancing a copy follows the forward link while preserving the original cursor. Construction creates an empty circular list. Appending a detached chunk joins it to the old tail and preserves its bounds. An existing mutable tail cursor advances to the newly appended chunk and then to the original end cursor. Unlinking it restores both endpoints | valid chunk and anchor links at the step being checked. The heap-limit proof uses these iterator operations for arbitrarily long finite lists. | — | empty, singleton and distinct endpoints on both word widths |
| External memory accounting (`verified/cxx/harness/external_accounting.cc`) | `ObjectHeap::external_memory`, `register_external_allocation`, `unregister_external_allocation` | ESBMC checks the deployed C++ with arbitrary starting counters. A registration adds exactly the requested bytes to the current count and the lifetime count (modulo 2^64). A release subtracts only from the current count. The unsigned reading preserves the entire word. | nonnegative sizes, sufficient registered bytes for a release, room in the unsigned current count for a registration, and ESBMC's atomic operations. The single-operation proof starts from arbitrary counters and also checks the empty-heap constructor. A separate two-thread harness checks every modeled interleaving of one registration with one release, with enough initial bytes and remaining capacity for either order. | — | native signed-limit crossing and release (`tests/ctest/heap-limits-test.cc`); replacing the atomic addition with a load and store loses an update in the two-thread harness |
| Heap accounting invariant (`verified/cxx/harness/heap_quota.h`, `heap_quota_step.cc`, `heap_quota_run.cc`; jobs `heap-quota-*`) | the entry points that change a heap's counters: `TwoSpaceHeap::allocate` with the old space's growth (`OldSpace::allocate`, `allocate_in_new_chunk`), `Process::allocate_byte_array`/`allocate_string` external, `VmFinalizerNode::free_external_memory`, `ByteArray::neuter`, `leave_primitive`, `update_pending_limit`, `ObjectHeap::gc`, `MessageDecoder::register_external_allocations` with `Process::adopt_external_allocations`; the `Process`/`ObjectHeap` constructors | ESBMC, both widths with the hosts' 32 KB pages and (since branch fix/receive-quota-ilp32) `ILP32-4k`, 32-bit words with the devices' 4 KB pages (`-DTOIT_HOST_SMALL_PAGES`, the devices' page size and width; their TOIT_FREERTOS floor source not compiled; before, no job had 4 KB pages) and, for the two floor jobs, `ILP32-esp32`: the ESP32 configuration (the firmware's platform macros and Kconfig values, the floor settings symbolic over their range, `heap_caps_get_free_size` by its contract H-CAPS; branch audit/device-config-coverage, "The model-checker jobs"), by induction: from any state with (A) the external counter the sum of the live registrations, (B) `P <= M`, `L <= M`, (C) old + new pages + external `<= max(M, 1 page)` (the slack: the initial page; since branch fix/receive-quota, before `max(M, 2 pages)` with `L <= max(M, 2 pages)`), each entry point keeps (A) to (C); a new process satisfies them (with `L = P`); a sandbox's page or external allocation leaves the floor plus the growth headroom free (the two checking sites) | the collector by its contract (H-GC; H-RECV, a received message's blocks within the room, is gone: since branch fix/receive-quota the code admits them, `Process::adopt_external_allocations`, docs/sandbox-guarantee.md section 7 item 14), the floor configuration summing to a word (H-CFG), the host's simulated heap counter far from `INTPTR_MAX` (H-SIM); ghost page counters for `Space::size`, contracts of the page installer, the free list, the new space's bump allocation; docs/sandbox-guarantee.md 1.2, "Heap jobs" | — | a page past the limit, an external byte past it, a refund lost, the pending limit uncapped, a new process without the quota's pending limit, the floor skipped at either site, the receipt's admission taken out (`heap-quota-receive-unchecked`), a message refused for good a page early (`heap-quota-receive-never-fit-early`), a new process whose first limit stays two pages (`heap-quota-run-first-limit`), and on `ILP32-4k` only the never-fit bound with the hosts' 32 KB page (`heap-quota-receive-never-fit-host-page`) |
| Default collection and the heap quota (`verified/cxx/harness/heap_quota_gc.cc`; `mc-mutants/heap-quota-gc.sh`; jobs `heap-quota-gc-old`, `-old-grow`, `-scavenge`, `-freertos`) and the counters' access check (`counter-access-check.sh`, `counter-access.txt`; check.sh section `counter-access`) | the real driver of `two_space_heap.cc` (scavenge, semispace swap, old-space collection: mark-sweep and compaction), `ObjectHeap::gc` with its limits, the chunk lists (`Space::size`, `append`, `remove_chunk`, `take_survivors`, the `SemiSpace` constructor and destructor), `take_spare_chunk`, `free_chunk`, `mark_chunk_ends_free`; the access check over every VM unit (host and esp32 flags, each also with TOIT_SANDBOX_RUST_GC) | from any state with the accounting invariant (A)-(D): the new space ends with exactly the to-space's page; no page held outside the spaces but the one-page spares; `O` changes exactly by the GROW chunks installed less the whole chunks freed, `E` exactly by the refunds of dead registrations; a collection that freed pages reports an old-space collection; the invariant after `ObjectHeap::gc`. The access check: the counters' fields are written only by the listed functions, which are called only as listed (H-GC's frame property, docs/sandbox-guarantee.md 1.2) | the inner loops by the contracts of the access check and of `heap-quota-grow` (GROW), `heap-quota-refund`, `gc-sweep-chunk`, `gc-compaction-*`, the phase jobs; the old-space collection in the scavenge families by the old families' result (S11); residual H-GC: the collector's memory safety | 2 old chunks, 1 object and root slot, 1 GROW step, 1 registration per family; LP64, ILP32, ILP32-4k, FreeRTOS ILP32 | the counters' exact transitions, the pages held, the invariant |
| GC counts (`prims/gc_count.render`) | primitive, two accessors, counter increment and collection accounting | exact counter selection, updates for each collection type, rollover | live process heap with valid counters and the collection type returned by the collector | 25 / 13 / 4 / 7 | skip rollover, omit compacting collections from the full count, return the wrong counter |
| Primitive `word_size` | complete body | the returned smi encodes the target word size in bytes | Smi::from | 4 / 2 / 1 / 0 | return bits |
| The loader's error roots (`loader/error_roots.render`, wave 8) | Program::has_valid_error_roots | the result is exactly `error_roots_ok` of the root table's error slots (heap references at or above MAX_TAGGED_ERROR, pairwise different addresses); ProcessGroup::create refuses a program for which it is false, which gives the `process` predicate its conjunct (a process's program passed the check) | VeriFast's pointer_limits for the stored roots | 13 / 13 / 1 / 16 | the comparison with the next root left out; the heap check taken out |
| The install-time check of the builtin classes (`loader/builtin_classes.render`, wave 12) | V2Verifier::builtin_classes_error and its helper builtin_class_error, Program::class_tag_from_class_bits, Program::instance_size_from_class_bits, Instance::fields_from_size | reads only the builtin class id table and the class bits at ids it checked against the table's length; a null result is `builtin_classes_ok` of the 23 ids (each a smi naming a class of the table that a 32-bit header can hold, with its tag and at least its fields); `prog_ok_from_check` (a proved lemma) gives `prog_ok` of the program's ids from it and `classes_agree` | the 23 builtin-id getters (macro-generated: contracts over the raw table, checked by ESBMC `program-class-ids-native` against the native getters and model/program_class_ids.h's indices, both widths); `classes_agree`: the model's class_tag and class_fields are the program's class bits (the heap bridge's meaning); the List<uint16> projections | 77 / 24 / 51 / 171 | the field check vacuous, the header bound left out, the list class with another tag, the range check one too weak |
| The install-time check of the builtin classes, native (`../harness/install_image_checks.cc`, wave 12) | builtin_classes_error, ESBMC on LP64 and ILP32 | the class bits are read only at checked ids | the class bits inside the image, as the layout check (the proven `image::x_layout`, format note 24; formerly the C++ image_layout_error, part 1 of this harness, without an LP64 verdict) gives them; the builtin roots are checked by the verifier itself (`image::roots_ok`, Verus; the C++ builtin_roots_error, which had no verdict, is deleted) | — | none: install-image-classes-range (the range check taken out, or one too weak) gave no verdict in 600 s on either width; the VeriFast mutants builtin-classes-* cover the check |
| The verdict log of a kept certificate block (`../harness/verdict_log.cc`, `mc-mutants/verdict-log.sh`; jobs `verdict-log-scan`, `-start`, `-keep`; fix/epoch-raw-bytes, review C2) | FlashAllocation::certificate_block_size, kept_certificate_block_size, program_certificate_size, program_reverified, record_reverification, reverification, keep_reverification (src/flash_allocation.cc), ESBMC on LP64 and ILP32 | the commit grants the log exactly when it fits the image, has a slot and is erased; the block is 8 + len bytes rounded up to a page; every read and write stays in the region (a heap object of exactly the registry's size); records go only into one slot of that log; the scan and a start without verification take only a whole record of this epoch and image (or the cache's entry); a cut-short record matches only its own epoch and checksum; a verdict computed while the flash was written is kept nowhere, else it is kept (in the log when it has a free slot or the record and the write works) | a region of arbitrary bytes whose writes clear an arbitrary subset of the bits they should; the header's log bit is the commit's (C3: no installer sets it), the log's pages stay the image's (C1), the flash is not encrypted (D2); the verdict cache and the write counter as stubs; certificate lengths with 0 to 3 slots of log (2 for keep), a block of two pages, one that does not fit; the region on one side of the signed midpoint | — | erased-check, any-record, slot-past-end, past-page, epoch-complement, end-off-by-a-slot, keep-generation, last-slot |
| The integer readers (`prims/read_bytes.render`, wave 8; the signed ones wave 9) | read_uint_big_endian, read_uint_little_endian, read_int_big_endian, read_int_little_endian (the C++ behind the Rust ports), Utils::wrapping_shift_left | every read inside the blob for any width and offset (negative ones become large unsigned ones and are rejected), no overflow or lossy conversion but the modular ones the C++ means (`truncating`, `unsigned-word-conversion`; the sign byte's uint8-to-int8, the shift by a run-time count whose range VeriFast checks), the heap unchanged up to the boxed result, `oom_clean`; not which integer the bytes give | the Blob decoder and Primitive::integer's contracts | 78 / 114 / 5 / 43 | the end check left out (a read past the blob); the little-endian loop one byte too high; wave 9: the old `width - 1` in int before the check (LP64: overflow for INT_MIN), the big-endian loop one byte too long, the little-endian sign byte one too high |
| The byte-array writers (`prims/put_bytes.render`, wave 9) | byte_array_replace, put_uint_big_endian, put_uint_little_endian (the C++ behind the Rust ports) | the MutableBlob decoded first (copy-on-write), the other arguments in the grown heap (`valid_arg`: is_large_integer, is_double and the Blob decoder take it); every write inside the destination's content (a writable byte array outside the program heap); byte_array_replace's legal memmove (the source may be the same byte array); no overflow or lossy conversion but the modular ones the C++ means (a value's low byte, the arithmetic shift `value >>= 8`); `grows`, `oom_unchanged` | the MutableBlob and Blob decoders' contracts, the error roots (`process`) | 52 / 141 / 5 / 45 | put_uint_little_endian's old `width - 1` (LP64), put_uint_big_endian's end check, byte_array_replace's length in the destination check, byte_array_replace reporting MALLOC_FAILED after the copy |
| The float writers (`prims/put_float.render`, wave 9) | put_float_32_little_endian, put_float_64_little_endian | 4 (8) bytes written inside the destination's content from the float (double) local; `grows`, `oom_unchanged`; not the bytes written | memcpy's contract for a float or double local (VeriFast has no float-to-bytes lemma); VeriFast's double-to-float conversion (math.h: total, as IEC 60559 defines it) | 31 / 72 / 4 / 25 | the 32-bit writer's end check two bytes weaker (one byte weaker still fits: the C++ is one byte stricter than needed), the 64-bit writer's offset check left out |
| Byte-array element writes (`prims/byte_array_access.render`, wave 9) | byte_array_at_put, byte_array_is_raw_bytes (the C++ behind the Rust ports: they decline for opaque byte arrays), ByteArray::Bytes::is_valid_index and at_put | the write only into the content of an internal or raw external byte array outside the program heap (asserted), at an index checked against it; an external byte array of another tag (a resource proxy) fails before its bytes are touched; the value's low byte (`truncating`, an explicit int64-to-uint8 conversion); `oom_clean`. Not byte_array_at and byte_array_length: they also read a mapped file's bytes (MappedFileTag), which the heap model has no bytes for | the object model's byte arrays | 27 / 34 / 2 / 1 | the program-heap check left out; the index checked only against zero |
| Allocation by size (`prims/allocating.render`, wave 10) | byte_array_new (the C++ behind the Rust port) | the int arguments' round trip (`truncating`), a non-negative length, the allocator's new byte array of that length, the memset inside its content; `grows`, `oom_clean`; the result an error with the heap unchanged or the new byte array | the allocator's contract (`Process::allocate_byte_array`) | see metrics.sh | the memset one byte late |
| Array expansion (`prims/array_expand.render`, wave 10) | array_expand, Array::copy_from, Array::content, Array::fill, Array::at_put_no_write_barrier, Utils::min (the C++ behind the Rust port) | the copy of min(length, old_length) words reads inside `old` (old_length checked against its length) and writes inside the new array (memcpy of the words as bytes: the prelude's exact pointer/char round trips), the fill writes inside it; the result's elements are the copied prefix and the filler (all good references: the heap invariant), every old object unchanged; `grows`, `oom_clean` | the allocator's contract (`ObjectHeap::allocate_array`), the write barrier's | see metrics.sh | old_length unchecked against the old array, one word more copied |
| String concatenation and slicing (`prims/strings.render`, wave 10) | string_add, concat_strings (the static helper and the primitive), string_slice, is_validated_string, utf_8_continuation_byte, String::MutableBytes::_initialize (both copy overloads), String::Bytes::at (the C++ behind the Rust ports) | every read inside the parts (the proven Blob decoder) and the receiver, every write inside the new string, the sum of the parts' lengths checked against MAX_CONCATENATION_LENGTH before it is added (no overflow, at most MAX_BLOB), the result's length (the sum; to - from), concat_strings' two decodings of each part equal, the primitive heap contract, `oom_clean` | the allocator's contract (`Process::allocate_string`), the Blob decoder's | see metrics.sh | the bound one byte higher (both), a failed part used, the slice's copy one byte longer |
| Boxed doubles (`prims/float_ops.render`, wave 10) | the eleven float primitives that box one double (the C++ behind the Rust ports) | the argument decoding (double, or smi / large integer / double for number_to_float), the result a new double or the allocation-failure error with the heap unchanged, `grows`, `oom_clean`; not the value | binary64 arithmetic, libm's fmod, sqrt, ceil, floor, trunc (contracts `requires true; ensures true`: no memory), the allocator's double | see metrics.sh | float_add returning its receiver |
| The last contract-only fallbacks (`prims/checked_conversions.render`, branch proofs/primitive-leftovers) | number_to_integer, smi_multiply, Utils::wrapping_mul; double_to_int64 and smi_product `checked-by` (the C++ behind the Rust ports) | the argument decoding (NaN, a double outside int64), the result the receiver, a good reference (Primitive::integer, a smi from smi_product) or an error with the heap unchanged, `grows`, `oom_clean`; the two conversions' contracts by ESBMC for every input (double_to_int64 also its value); not smi_product's exact product | Primitive::integer's proof, the allocator's contract, Double::value's, libm's isnan | see metrics.sh | the conversion's verdict ignored, two boxings (VeriFast); the range one too weak, the smi tag lost (ESBMC) |
| Integer arithmetic (`prims/int_ops.render`, wave 10) | ten integer primitives and Utils::wrapping_add, _sub, _mul, _negate, _shift_left (the C++ behind the Rust ports) | the argument decoding, the modular uint64 arithmetic of the wrapping helpers (`truncating`), every shift count in [0, 63], the result a good reference (Primitive::integer: a smi or a new large integer) or an error with the heap unchanged, `grows`, `oom_clean`; not which integer | Primitive::integer's proof and the allocator's contract | see metrics.sh | a shift count unchecked (two) |
| Bitwise and additive integers (`prims/int_bits.render`, wave 12) | smi_and, smi_or, smi_xor, large_integer_and, large_integer_or, large_integer_xor, smi_add, smi_subtract, large_integer_shift_right, Utils::wrapping_add, wrapping_sub (the C++ behind the Rust ports) | the argument decoding, a bitwise operation of two smis a smi and of two int64s an int64 (the range lemma of `^` proved from the Z definitions: bitops.gh's `bitxor_signed_limits` states `|`), smi_add's `goto overflow` (both paths), every shift count in [0, 63] (asr_int64), the result a good reference or an error with the heap unchanged, `grows`, `oom_clean`; not which integer | Primitive::integer's proof, the allocator's contract | 93 / 106 / 9 / 170 | the shift count check left out, smi_xor's large path stored in a smi |
| Raw float conversions (`prims/float_raw.render`, wave 12) | float_to_raw, float_to_raw32, raw_to_float, raw32_to_float (the C++ behind the Rust ports) | the argument decoding, raw32_to_float's 32-bit check (the modular conversion and shift, so that the uint32 conversion is exact), the result a new double, a good reference or an error with the heap unchanged, `grows`, `oom_clean`; not the values | bit_cast (contract only, as in the encoder and decoder), VeriFast's double/float conversions, Primitive::integer and the allocator's double | 25 / 30 / 9 / 47 | raw32's range check left out, raw_to_float returning its argument |
| Primitive `string_from_rune` (`prims/string_from_rune.render`, wave 12) | string_from_rune (the C++ behind the Rust port) | the int argument's round trip, INVALID_ARGUMENT outside [0, MAX_UNICODE] and for a surrogate, the bytes in a local array of the sequence's length (the array-initializer rule; each byte the modular int-to-char conversion), the proven Process::allocate_string copying exactly that array, the result a new string of 1 to 4 bytes or the allocation-failure error with the heap unchanged, `grows`, `oom_clean`; not that the bytes are the encoding | the allocator's contract (`Process::allocate_string(word)`) | see metrics.sh | the four-byte branch allocating 5 bytes |
| Blob primitives (`prims/blob_helpers.render`, wave 12) | string_length, json_skip_whitespace (the C++ behind the Rust ports) | the proven StringOrSlice and Blob decoders, every read inside the decoded content, the result a smi (a length, an index in [offset, length]) or an error; the heap unchanged | the decoders' contracts | see metrics.sh | json_skip_whitespace's loop one byte past the end |
| Hashing blob primitives (`prims/blob_hash.render`, wave 12) | blob_hash_code, hash_simple_json_string, String::compute_hash_code_for (the C++ behind the Rust ports) | the proven Blob decoder, every read inside the decoded content (the hash reads the slice it is given: the blob, or the bytes from the offset to the closing quote), the hash's modular uint16 arithmetic (`truncating`), the result a smi or an error; the heap unchanged; not which hash | the decoder's contract | see metrics.sh | hash_simple_json_string hashing one byte past the quote |
| Primitive `string_at` (`prims/string_at.render`, wave 10) | string_at, Utils::is_utf_8_prefix; bytes_in_utf_8_sequence and payload_from_prefix from `utf8/` | every read inside the decoded string or slice (StringOrSlice: the proven Blob decoder) for any bytes, the sequence length at most 4 before payload_from_prefix, no overflow in the decoded value, the heap unchanged; the result a smi, the null object or an error | the Blob decoder's contract | see metrics.sh | the fix reverted, either half of it taken out |
| UTF-8 (`utf8/`) | Utils::utf_8_to_16, bytes_in_utf_8_sequence, payload_from_prefix | verified (Z3) | none | 57 / 45 / 1 / 169 | 07c24665: UB shift at payload_from_prefix; without the length check: the read past the input. Also checks sizing failure, surrogate width and initialization of the second output unit. |
| UTF-16 (`utf8/utf_16_to_8.render`) | Utils::utf_16_to_8, Utils::utf_16le_to_8, read_utf16le_unit | verified (Z3) | readable little-endian byte pairs and an optional writable byte buffer | 60 / 73 / 1 / 70 | byte order, four-byte lead, surrogate replacement, output capacity and write count |
| Rust raw memory (`rust/`) | view.rs: string_len, string_byte; trial: field, array_length, element | verified (VeriFast Rust, host) | predicates over the words (bridge `heap`) | — | `i <= len` fails at the read |

Not attempted, in order of exposure, with what blocks each:

| C++ | Blocker | Estimate |
|---|---|---|
| take_buffer, the destructor, encode_bytes_external, encode_rpc_reply_external, encode_arguments, encode_bundles | trusted callers (C or the boot), not reachable with untrusted data; the copied_ table would need its ownership modelled (the malloced copies) | 1-2 days |
| the decoder's remaining callers and the rest of the sender side: tison_decode (the Blob argument is the content of a heap object, which the allocations must not touch: the allocator's contracts over `heap_holes`), ExternalSystemMessageHandler::run (the handed-out block: decode_external_data gets it from the message, wave 5), process_send and spawn (the encoder's copies of any object graph and its transfers: take_buffer neuters byte arrays, a heap change; the scheduler's send_message_from with its policy checks; the mailbox quota accounting of Process::_append_message and remove_first_message). Wave 6 did the external handlers' sender side (`sender/`): its encoder model (`ext_encoder`, copies owned in the table) is the start for the general encoder | the encoder unit's tables with ownership of the copies (enc_tables) and of the transferred bytes; the holes form of the allocator's contracts. Wave 7: reviewed (the mailbox quota accounting, ExternalSystemMessageHandler::run, process_send's failure paths with the allocation-failure test): no bug; not proved. Since branch proofs/resource-bounds the mailbox quota accounting is model-checked as an inductive invariant over the three mailbox operations (`mailbox-quota-step`, `mailbox-quota-notice`, `mailbox-quota-run`, harness `mailbox_quota.h`; docs/sandbox-guarantee.md clause 9) | 3-4 days |
| ProgramOrientedEncoder / EncodeVisitor (encode_error, encoder.cc) | Object traversal and the program and stack data used to produce a trace. The native output buffer has a separate LP64 and ILP32 proof. | 4-5 days |
| toit_v2_allocate_exception (Verus contract gc_allocate_exception), toit_v2_allocate_array (the checked loop only, until 2026-12-26) | a word from Rust stored as an object reference (the exception's value or the checked loop's filler): in VeriFast's C model an integer-to-pointer cast has no provenance, the model's references are pointers with provenance; either an address-based `good` in the model or `-assume_no_provenance` for these functions alone (the exposed-provenance semantics the Rust side has, `IsExposed`); the exception also needs encode_error. Wave 7: VeriFast 26.10 documents `-assume_no_provenance` as unsound even at -O0, so the route is a translator rule rendering `reinterpret_cast<Object*>(w)` as a contract-only conversion (`requires` the word encodes a member of objs or a smi, `ensures good(objs, result) && (uword)result == w`: the exposed-provenance step, one named assumption) | 1-2 days (the provenance), 4-5 days with encode_error |
| the fields of a new instance (null), a double's bits, a byte array's zeros (Verus `new_instance`, `Body::Double(bits)`, `Body::Bytes(0...)`) | outside the VeriFast heap model (only the header of a double is modelled; blob contents unconstrained): the allocator's contract cannot say them. Why it is harmless (wave 7): the Verus side's payload clauses are claims about the allocator (src/heap.cc writes the null object into every field before the header, `_initialize(value)` the double, `_initialize_no_write_barrier(length, filler)` the elements, the byte arrays are cleared: the `byte-array-initialization` check), which is GC-class trusted code like the `heap` bridge itself; no rendered C++ reads a payload it did not write, so no VeriFast proof depends on them | 1 day (payload words in the model) |
| the remaining C++ primitives of the untrusted set (see the coverage inventory below) | Task, message and timer primitives depend on scheduler contracts | 0.5-1 day each |

The C++ write guard checks membership in the half-open interval starting at the
loaded program's address. The process constructor caches the byte length from
the flash header's 16-bit page count. VeriFast proves that conversion, including
the zero length for an absent program, and the address comparison used by
mutable blob decoding. ESBMC checks the native packed-header read and compares
the guard with a wider-integer interval for arbitrary machine-word inputs on
both ABIs. The native harness also checks the address and length written by
`v2_program_tables` for Rust. The cross-language layout test checks both offsets.
The loader still supplies a live image of the declared length, and
the process invariant ties the cached length to that image.

CRC, time and decimal parsing share the proof of `Primitive::integer` in `prims/integer.render`.
A small result encodes its exact input and preserves the heap. Outside that
range the allocator either supplies a fresh large integer while preserving
all existing objects, or the primitive marks the allocation-failure root
and preserves the entire heap. The allocator contract supplies the new
object's class and payload. ESBMC checks the C++ allocation body given fresh
raw storage or exhaustion. It checks the requested size, class ID, tag and
full signed value. The initializer and getter copy eight bytes so a payload
can start at a four-byte boundary. VeriFast tracks those bytes through the
write and read and carries the payload equality to the Rust boundary and
primitive boxing helper. Raw space allocation and its relation to the
abstract heap remain trusted.
The CRC loop borrows each input slice for one read, so the data and byte
table may overlap. The list-table case checks the backing array and decodes
each selected entry. The primitive postcondition covers sandbox safety.
The CRC algorithm suites check the checksum values.

The encoder, decoder and blob validation primitive import the same generated
`Utils::is_valid_utf_8` declaration. VeriFast checks its C++ wrapper.
Frama-C/WP checks the implementation in `src/utf_8_validator.h` for each
word width. Given a readable slice of any nonnegative length, both ASCII
loops and the state-machine loop terminate, read within bounds and leave
caller memory unchanged. The word read uses the C library contract for
`memcpy`. The postcondition leaves the returned boolean unspecified.
Run `run.sh --quick utf8` for the validator and conversion proofs.

The object-model rendering imports contracts for `Smi::from`, both
`Smi::value` overloads and the signed 64-bit `Smi::is_valid` instantiation. VeriFast checks portable arithmetic definitions
in `model/smi.c` against the rendered declarations for each word width.
ESBMC compares the same definitions to the release C++ inline functions
in `src/objects.h`, for every in-range integer and every even tagged word.
The range test covers every signed 64-bit input on each target.
These operations have no loops or heap loads. The comparison
uses ESBMC's target semantics for pointer casts and signed shifts.
Run both checks with `run.sh --quick smi`.

The FFI rendering uses the release configuration with optional hardware profiling disabled.

### EC618 mailbox atomics

Run `run.sh --quick ec618-mailbox` for the source-level checks.

The Cortex-M3 code emitted for the event worker was checked once, in the
EC618 release build's event-source object and in both final format-2 slot
links (after `make ec618-relocations EC618_BYTECODE_FORMAT=2`), by a script
that has since been removed. That result is unchecked now (see [EC618
linked-image results](#ec618-linked-image-results-unchecked)). What it
covered: in a linked image, the resolved branch destinations and singleton
addresses; the relocation build separately compared the relocated canonical
body with the independently linked slot B. It checked the two publish loops,
UART exchange and completion-bit clear, including retry branches, barriers
and the position of the generation store and load, and followed startup,
both producer paths, worker dispatch and queue retirement. For a relocatable
object it checked the call relocation types, targets and branch addends, and
bound each singleton load or store to the same symbol at offset zero. Under
the Cortex-M exclusive-monitor and barrier semantics, each failed attempt
preserves memory and retries, and each successful attempt implements the
specified word update. Eventual success under contention is an additional
hardware and scheduling assumption.

The scheduler and completion-semaphore checks of the linked images were
likewise run once, independently of the historical allocator layout,
against the base ELF used for the slot links: both final format-2 slots
passed against base fingerprint `f0ae7c907be49d8af02ea2dbcfa6aecf`
(unchecked now).

### EC618 linked-image results (unchecked)

The checks of linked EC618 images (the base firmware ELF, built from the
vendor SDK, and the VM slot ELFs of an EC618 build) were Python scripts that
disassembled the images with ARM GNU objdump, read symbols and DWARF with
pyelftools, matched the Thumb instructions against expected encodings, and
ran Z3 or CBMC on models of the matched code. The images are not in the
repository; they come from an EC618 build (the base from the vendor SDK,
the slots from `make ec618` with the ARM toolchain), which the matrix does
not do. The scripts were removed on 2026-11-24 (no Python in the
repository), and no port replaces them. Nothing
checks the results below any more: each is a recorded observation about the
firmware builds named here, and is trusted. A new base or slot build has
none of them.

What is still checked:

- The SMT models the scripts ran on (`heap/ec618_*.smt2`: the memmove and
  memset loops, page classification, chunk admission and append, the
  scavenger's copy and capacity, object and external extents, object and
  process roots, the remembered-set scan, the survivor watermark, the
  small-block grant and release, the free-list buckets, arena return and the
  scheduler's resume countdown). `heap/smt-models.sh` runs Z3 (of Frama-C's
  opam switch) on each and requires its listed verdicts, in order: `run.sh
  ec618-smt`. Two self-tests (`ec618-smt-mutant/...`, not with `--quick`)
  make the page-classification bound and the survivor-space capacity test
  off by one and require a changed verdict. These check the models only:
  that a model is the linked Thumb code was the scripts' part and is
  unchecked.
- The source-level EC618 entries of the matrix (`gc-heap-range-ec618`,
  `gc-metadata-layout-ec618`, `gc-ec618-*`, `ec618-thread-spawn`,
  `ec618-thread-map`, `ec618-mailbox`, `ec618-mailbox-race`,
  `ec618-event-worker-start`), which run on the C++ sources.

Not checked: `heap/ec618_allocator_abi.c`, the CBMC model of the allocator
veneers, includes the instructions and addresses extracted from a base ELF
and has no run in the matrix.

The recorded results (current format-2 slots against base-v5 fingerprint
`f0ae7c907be49d8af02ea2dbcfa6aecf`, or the historical allocator ELF with
manifest fingerprint `b11a03ffa2790e3009abc87587810b4b` where stated):

- GC range, metadata reservation request and descriptor publication against
  the base used for linking; all six table placements, the initial page-type
  fill and the lookup arithmetic. The same metadata request through base
  heap registration and first-fit page allocation under the page ownership
  and exclusion contracts. Normal object-memory teardown and both setup
  rollback paths to metadata release, and the base allocator's release of a
  live page run.
- The linked chunk check: admission, construction of the initial spare,
  owned-chunk metadata fills, space insertion, object construction and
  collector size reads, scavenger spare selection, copy capacity, copying
  and forwarding, survivor and spare handoff, and page-type clearing before
  chunk release. Small-block bucket selection, splitting and zeroing, all
  four coalescing cases, boundary-tag repair, free-list updates, and the
  return of a fully coalesced arena to the page allocator. The scheduler
  proof on the same base, including SysTick and PendSV setup, and which
  task-tag table entries the linked allocator wrappers read and write.
- memmove (historical allocator ELF): the allocator call and the forward
  copy instructions matched, then loop initialization, termination, bounds
  and byte preservation for every lower destination and nonwrapping source
  range. A change in the matched code requires reviewing the instruction
  model against the new ELF.
- GC metadata fills, with the dynamic completion semaphore: its constructor,
  initial queue fields, worker give, join receive and deletion path; the
  linked count arithmetic for both possible token counts, including a second
  give to a full semaphore; the empty receive through its event-list calls
  and retry branches. The linked timeout helper preserves an indefinite
  wait; for finite waits, expiry and remaining ticks against a 33-bit
  elapsed-time model across at most one wrap between samples. The linked
  wake and queue-unlock paths: ready and pending-ready insertion, the
  priority comparison and the number of deferred wakes. For indefinite
  waits, event-list insertion and the transfer from the ready list to the
  suspended list; given a valid sorted list, equal-key ordering and every
  word changed by the insertion. For a single worker and exclusive joiner,
  completion-token publication, consumption and retirement, including
  preemption immediately on critical-section exit; the linked worker's
  remaining instructions and the joiner's queue release, descriptor release
  and handle reset.
- The direct branches used by chunk initialization and destruction to the
  base memset, and the loop's byte effect for every 32-bit length. For page
  classification, the compiled range test and fill arguments against the
  slot's debug field layout. The chunk initializer, executed symbolically:
  all four calls' byte values and extents against their tables. For
  firmware setup, the page-rounded reservation size, placement of all six
  tables, four commit calls, page-type fill and five stored biases on the
  successful path (the heap range nonempty with a representable page-rounded
  end). The release statistics wrapper, for the linker fallback and the
  registered range in the historical allocator ELF: the registration
  arithmetic, descriptor writes, both initial free-list fragment insertions,
  bounds loads and statistics output stores, assuming serialized
  initialization and preservation of the live allocator header by subsequent
  heap operations. For either reported range, the seven-page request into
  the base allocator, its compiled search against first-fit for every
  occupancy pattern, and the descriptor writes and zero-fill extent under
  exclusive ownership. Metadata teardown through base `free`: the status
  changes and counter deltas for every legal ordinary page extent and
  neighbor condition.
- The heap lock through task suspension, the application PendSV vector and
  suspended switch path, and the decrement on unlock. For the outermost
  resume, the linked list operations, ready queue selection, deferred tick
  replay count and PendSV request. Both list splice helpers decoded, with
  their exact memory effects, including cursor repair and the embedded
  sentinel. On first task registration, initialization of all 61 list
  headers and publication of the delayed-list pointers; the task
  constructor's item owners, container fields and priority clamp. The task
  frame: the dynamic creation path, initial register slots, saved stack
  pointer and SVC restore layout for valid word-aligned stacks of 18 to
  65,535 words. The linked tick path: suspended tick accumulation,
  wraparound, removing the due prefix, moving tasks to their ready queues and
  the resulting yield decision, assuming valid scheduler objects, priorities
  and sorted delay lists. Interrupt-side heap access remains a dependency.
- The allocator ABI (historical allocator ELF): the linked implementations
  of `aligned_alloc`, `malloc`, `realloc` and `free` followed to their port
  entry points, with the arguments, the original return address, balanced
  stack use and the early return for `free(NULL)` (11 CBMC properties).

The separate `ec618-thread-spawn` ILP32 gate of the matrix extracts the
current VM wrapper and checks admission, publication and failure cleanup
under modeled RTOS calls. It also exercises synchronous entry, joining
before or after completion, and immediate resource reclamation when the
worker signals. It runs the production thread map through parent/worker
switches, including worker completion inside the modeled RTOS task creation
call. The `ec618-thread-map` gate checks lookup, insertion, replacement and
removal in the configured map, including cache publication at interrupt
mask restoration.

### The primitives of the untrusted set

The untrusted policy allows 141 core primitives, `bitmap.byte_zap`,
`bitmap.blit` and the 7 timer and events primitives
(docs/sandbox-primitive-audit.md). 106 core primitives run as proven Rust
ports for untrusted programs (verified/core/src/prims: **Rust-verified**).
The other 44 are C++. Their status here: **VeriFast-verified** (the
primitive's body, with its ARGS expansion, proved), **ESBMC-verified**
(the native primitive and argument macros model-checked on LP64 and ILP32), **partly** (the C++
it calls on untrusted data proved, the primitive's own glue contract
only), **contract-only** (only the primitive contract of TRUSTED.md
section 8, which the Rust proof assumes; reviewed and fuzzed by the
audit).

| Primitive (C++) | Status | What is proved |
|---|---|---|
| `task_receive_message` | VeriFast-verified (wave 5) | Message ownership on every path and the heap contract up to finalizer bits. A pending callback takes priority over the mailbox. The proof identifies its closure and the resulting runnable and registered lists. Since wave 8 an out-of-memory result leaves the mailbox unchanged (its first message queued and whole). |
| `main_arguments`, `spawn_arguments` | VeriFast-verified (wave 5) | as task_receive_message |
| `task_has_messages` | VeriFast-verified | negative allocation allowance returns the exact marked allocation error. Otherwise the result is the process boolean for a runnable finalizer or a nonempty mailbox. The heap and mailbox are preserved. The rendered readiness accessor checks the runnable queue’s head. The allowance, mailbox peek and cached boolean accessors supply the other observations. |
| `random` | VeriFast-verified | returns the low 28 bits of the xorshift128+ output as a nonnegative Smi. The proof covers both state words, the exact seeded transition, and the modular sum. The seed-copy proof covers every buffer length, including partial words, and preserves the input. On the entropy-mixer path the first draw either fills the seed or triggers a full fallback fill. The entropy provider and the EC618 hardware path remain trusted. |
| `get_real_time_clock` | VeriFast-verified | a successful call returns a fresh two-element array containing the sampled seconds and nanoseconds in order, including boxed values. Covers array allocation failure, clock failure, and failure to box either integer. Assumes the OS clock and shared allocation contracts. The checked Linux ABIs use signed long for both fields. |
| `time_info` | VeriFast-verified (wave 4) | no overflow or lossy conversion for any int64, fields smis |
| `bitmap.byte_zap` | VeriFast-verified | the memset inside one writable byte array; the retry rule (`oom_unchanged`, wave 8) |
| `process_send` | ESBMC-verified | Checks argument errors, policy and boot-target checks, both encoding passes, quota and allocation failures, publication, mailbox charges and delivery results. The traversal contract assumes the same byte counts on both passes. General correspondence between the input graph, encoded bytes and transferred owners remains open. |
| `byte_array_is_valid_string_content` | VeriFast-verified | argument decoding, slice bounds, read-only validation and preserved heap |
| `platform`, `architecture` | VeriFast-verified | the Linux x86 and x86-64 providers return terminated literals. Each primitive allocates a fresh string of the provider's length or returns the marked allocation error. The shared copy checks the destination contains exactly the source bytes before restoring the heap invariant, for both internal and external strings. Allocation by length and the C library remain contracts. |
| `word_size` | VeriFast-verified | exact tagged result on both word widths |
| `byte_array_convert_to_string` | VeriFast-verified | checks arguments and bounds, runs the read-only UTF-8 validator on the slice, and copies only after it accepts. Success produces a fresh string of exactly `end - start` bytes. A marked error preserves the modeled heap. Allocation by length remains a contract. The model tracks the backing object and slice bounds across allocation. Byte-for-byte preservation by the allocator between validation and copying is still open. |
| `string_to_utf_16` | VeriFast-verified | Checks the string or slice, bounds the doubled allocation size, and returns a fresh byte array only if the destination is aligned and the writing pass reports exactly the measured number of units. The proof covers allocation failure and a write pass that needs fewer or more output units than the sizing pass predicted. Both passes read within a live source slice. The allocator contract preserves object identity and bounds. Preservation of the exact source payload across allocation remains open. |
| `crc` | VeriFast-verified | all six arguments, empty and invalid ranges, bounds for the data and either 256-entry table, checked shift counts, integer result or marked error |
| `time` | VeriFast-verified | boolean argument, either signed 64-bit clock reading and integer result or marked error. The platform clock implementations supply the readings |
| `add_finalizer` | VeriFast-verified | Rejects an ineligible key, accepts an eligible program-heap key without registering it, and reports an existing active finalizer. For a mutable eligible key the queue helper prepends the callback with the correct weak-map status or reports allocation failure. The body sets the header flag only after success. |
| `remove_finalizer` | VeriFast-verified | A non-heap argument gets the marked type error. Program-heap keys, non-instances and inactive instances return false and preserve the state. An active mutable instance returns true. The specialized loop removes every registration for the key and preserves survivor order. The native deletion contract and mapping of modeled fields to native subobjects remain trusted. The body then clears the flag, preserving every other header bit. |
| `spawn_method` | VeriFast-verified | An invalid method returns the tagged integer -1. A valid legacy method returns its bytecode offset. A valid format-2 method returns its index in the loaded table, or -1 when its entry is absent. The legacy offset must fit a tagged integer. |
| `task_new` | ESBMC-verified | Checks the argument and allocation errors, the sole initial code slot and empty frame state on format 2, and the legacy interpreter call order, dispatch entry and restoration of the calling task. Successful allocation supplies a fresh task with a valid stack. The legacy interpreter operations are modeled. Separate checks cover task ID representability and rejection before allocation on exhaustion, plus stack initialization for every supported stack length given a valid card mapping. |
| `task_transfer` | ESBMC-verified | Checks argument errors, self-transfer, the dead-target error, detachment, the active task and epoch, legacy save/load ordering and format-2 stack card writes. The first-transfer proof checks each destination word for every supported stack length, the two frame records, saved bci, preserved code and early rejections. The transfer assumes a saved running stack, valid task layouts and GC card mapping. Legacy interpreter operations are modeled. |
| `encode_error` | ESBMC-verified | The [primitive body](../harness/encode_error.cc) passes the original arguments and stored stack to the encoder, reloads the stack on both encoder outcomes, and returns the exact marked error or a fresh byte array containing the encoded bytes. Checks both internal and external result layouts and native-buffer release on every return. Traversal, interpreter stack operations, result allocation and libc supply contracts; the traversal's (ProgramOrientedEncoder, EncodeVisitor, Stack::frames_do) is proved by the encode-trace-* jobs ([harness](../harness/encode_trace_readonly.cc): it writes no heap object and no program data). |
| `process_current_id`, `process_system_id` | VeriFast-verified | A live process returns its tagged ID. The system ID is the boot ID observed under the scheduler mutex, or -1 when absent. ID assignment stops at the representable limit and exhaustion persists. The VM singleton, process lifetime and lock contracts remain assumptions. |
| `gc_count` | VeriFast-verified | Reads the process heap’s total collection count as an exact tagged integer. The update proof covers all three collection types and rollover at the representable limit. It assumes a live heap with valid counters and the collection type supplied by the collector. |
| `seconds_since_epoch_local` | VeriFast-verified on Linux | Checks six signed 32-bit calendar arguments in order, the wrapped year offset and the null/true/false DST flag passed to libc. A successful `mktime` result, including -1, goes through integer boxing. Failure returns the process null object. Linux libc supplies the calendar conversion and its weekday success indicator. The cached roots and allocator supply their shared contracts. |
| `array_new` | VeriFast-verified | Checks the length and its type, returns the shared empty array for zero, and delegates positive lengths to the verified primitive allocation wrapper. The [object-heap constructor check](../harness/process_array_allocation.cc) establishes the requested extent, builtin class, length, and every filler word on ILP32 and LP64. It uses the [verified initializer](ffi/array_init.render) at an arbitrary observed slot and checks that the reserved storage meets its preconditions. It follows the native two-space retry, charging the exact extent of an old-space array and marking its card before initialization. The individual space providers supply aligned reservations or exhaustion. The check assumes a valid program class table and card mapping. |
| `smi_divide`, `smi_mod`, `large_integer_divide`, `large_integer_mod` | VeriFast-verified | Exact signed quotient or remainder, including the minimum integer divided by −1, immediate or boxed zero divisors, wrong types and boxing. The native division-error accessor is checked by the division-error-root ESBMC harness. |
| `int_parse` | VeriFast-verified | Decodes all four arguments, checks the slice and the 18-byte limit, and boxes the signed value of its decimal digits. The parser terminates, preserves the bytes, and rejects invalid signs, bytes, and leading or trailing separators. Integer boxing uses the shared allocator contract. |
| `int64_to_string`, `uint64_to_string`, `printf_style_int64_to_string`, `smi_to_string_base_10` | VeriFast-verified | All four decode their arguments and select signed or unsigned formatting. For bases 2–36 the writer stays within 65 bytes, terminates and supplies the allocator with canonical lowercase digits and the required sign. The proof checks the exact argument and radix errors. String allocation uses the shared allocator contract. |
| `float_round` | VeriFast-verified | Checks both arguments and their exact type and precision errors. The decimal scale is exactly 10 raised to the requested precision for 0–15. Success preserves the receiver or allocates one fresh double. Marked errors preserve the heap. The double payload, binary64 arithmetic, libm and the underlying allocator remain trusted. |
| `float_parse` | VeriFast-verified | The entire selected slice must be consumed. Direct string suffixes use the string’s trailing NUL. Other inputs use a terminated copy which is freed on both parser outcomes. The proof covers argument and slice checks, the unsigned input to `isspace`, buffer bounds, embedded NUL rejection, and boxing or a marked error. Numeric conversion and character classification use libc contracts. The image loader checks the trailing NUL for internal and external strings. The allocator and GC supply this invariant for runtime strings. |
| `float_to_string` | VeriFast-verified | Checks the receiver, special values and precision branches. Fixed-precision formatting retries once and frees the temporary buffer on success and failure. The shortest writer checks Dragonbox’s returned components, extracts up to 17 digits and emits a terminated string within 26 bytes in every notation. Numerical conversion relies on Dragonbox and libc. The proof covers memory safety and result or error representation. |
| `utf_16_to_string` | VeriFast-verified | Checks the input byte slice and its even length, computes the UTF-8 size, and checks it fits a Smi before allocation. On LP64 the full possible expansion fits. On ILP32 an unrepresentable result length yields OUT_OF_BOUNDS. Success returns a fresh string containing exactly the encoding of the bytes read by the writing pass. Allocation failure and a changed output length produce marked errors. Preservation of the original input bytes across allocation remains open. |
| `bitmap.blit` | VeriFast-verified | Decodes all eleven arguments. Copy-on-write destination allocation preserves the remaining references. Each pixel borrows and returns its source, optional lookup and writable destination slices in order, allowing overlap. The loops terminate, stay within both buffers and reject excess work before the first pixel for either an uninterrupted-run quota or a total CPU quota. ESBMC also checks all six pixel results and preservation of unrelated bytes. The shared heap, allocator and live process-policy reference supply their contracts. The retry rule (`oom_unchanged`, wave 8). |
| `events.register_monitor_notifier`, `events.unregister_monitor_notifier` | ESBMC-verified | The native bodies check proxy representation and tag, group membership and the event source. Registration rejects closed proxies and propagates monitor allocation failure. Unregistration accepts closed, correctly typed proxies without a callback. A live, matching pair calls the owning source exactly once with the original arguments. |
| Event monitor lifetime | ESBMC-verified | The native registration and cancellation bodies create a monitor and reusable message, replace the object, or roll back after either allocation fails. From an empty root list and mailbox, the gate checks exact root membership, immediate sends on nonzero resource state and cleanup before or after dequeue, with leak checking. Allocation uses symbolic failure and placement construction at a stable address. Cancellation runs under the source mutex, and the modeled scheduler publishes to a live receiver through the native mailbox. The separate monitor-scavenge gate verifies the callback used in the lifetime check for a two-word young object and space for one copy. The native visitor forwards its monitor and optional global alias. The native receive primitive, with no runnable finalizers, reads the surviving object or returns program null after cancellation. The monitor-scavenge checks use the native size calculation on a valid class table and cover successful promotion, young copying and failed promotion. They check preservation of an outstanding old-space GC request, creation of one on fallback, and each alias’s remembered-set flag. Source extent, allocation outcomes and root visitation order are assumed. |
| `events.read_state` | ESBMC-verified | Rejects invalid or closed proxies and mismatched groups before acquiring the mutex. The native read returns the sampled mask and clears the state inside the critical section. The primitive preserves both argument slots and returns the tagged bits of the sampled mask. Exact numeric representation requires the mask to fit a Smi on ILP32. |
| `timer.arm` | ESBMC-verified | Checks the timer proxy and decodes either a Smi or a boxed signed 64-bit deadline. Success passes the original timer and exact deadline to the singleton event source once and returns program null. Rejection leaves the queue operation uncalled. With zero to two sorted peers and an optionally linked target, the same gate runs the native queue update and unregistration callback. It checks exact forward and backward links, stable placement at equal deadlines, event-state preservation on a no-op, and the signal decision under the source mutex. The separate timer-dispatch gate checks the native timer thread, event state update and monitor notification decision. |
| Timer thread dispatch | ESBMC-verified | Starts with zero to two sorted timers, arbitrary signed deadlines, event masks and optional monitors. The check cuts at the next outer loop header. A live round dispatches exactly the due prefix, leaves the pending queue linked in both directions, and waits only when it dispatched nothing. A stopped thread skips the round. A modeled condition wake preserves the queue and may set the stop flag. Time comes from a nonnegative monotonic clock. EC618’s freertos-wait gate checks conversion to finite 1 kHz tick counts for every signed 64-bit delay. The scheduler-notify gate checks the scheduler's send under nested scheduler and mailbox locks, a second send with or without an intervening dequeue, unchanged quota charges, and the ready queue for every receiver state. It starts with a live notifier, at most one preceding message and one ready peer. The RTOS wait and worker wakeup use contracts. |
| `timer.init` | ESBMC-verified | Heap proxy allocation precedes the caller's group quota check. Only admission and successful native allocation construct and register a group with the caller and timer source, then publish its typed proxy. Each failure returns its own error. Heap allocation, admission, group-list insertion and nonthrowing allocation are modeled. |
| `timer.delete` | ESBMC-verified | Only an open timer in the supplied group reaches unregistration. Success closes its proxy and decrements a positive quota count once. Rejection preserves the proxy and quota, including on retry. Native list removal and destruction are assumed. |
| `timer.create` | ESBMC-verified | Checks the group proxy, exact errors, quota reservation and rollback on native allocation failure. Success registers the initialized timer before publishing its typed proxy. The harness models allocation and group-list insertion and assumes the live timers fit in the address space. |

Of the 150 allowed primitives, 106 have Rust ports with proofs, 33 have
VeriFast body proofs and 11 have ESBMC body proofs.
Behind the 106 ports, the C++ of 64 has a VeriFast body proof (wave 9:
9 more; wave 10: 27 more; wave 12: 18 more, below; branch
proofs/primitive-leftovers: number_to_integer and smi_multiply), the other
42 are contract-only. Counted by `metrics.sh`
(its last line: the primitives of CONTRACTS.toml's [prim_retry] whose
`primitive_NAME` has a rendered, not contract-only, definition, split by
`family` in verified/core/src/prims/mod.rs). Wave 8's "2 of the 106" was
an undercount: array_new, the four integer divisions and
string_write_to_byte_array, listed above with their C++ proofs, have Rust
ports too (8 before wave 9).
All 42 are unreachable from untrusted code (proved in Verus:
`prims::never_falls_back`, the ensures of `prims::call` and
`rarrays::rust_primitive_r`; the list has 45 ports: smi_mod,
byte_array_is_raw_bytes and byte_array_at_put are VeriFast-proved too),
so none is contract-only and reachable (2 before branch
proofs/primitive-leftovers, number_to_integer and smi_multiply; 10 before
branch prims/trust-round, 28 before wave 12, 55 before wave 10; the list
and what blocked each: "The reachable contract-only fallbacks (wave 12)"
below). Counted by
`contract_check.toit` (verified/check.sh section contracts), which checks
CONTRACTS.toml `[unreachable]` against the Verus list.
These counts classify primitive names. A port can still delegate a case
to C++, as `concat_strings` does for a malformed slice
(`verified/core/src/prims/blob.rs`); which cases, per primitive, is
"When the C++ behind a port runs" below. Body proofs also rely on the
contracts of their callees, including the allocator.

`process-send-body` runs the production primitive and message constructors on
ILP32 and LP64. It checks the exact return value and which stages run for
each argument, policy, quota, allocation, encoder and scheduler outcome.
The scheduler observer checks the destination, sender identity, message type,
combined inline and external byte charge, and both mailbox limits. Allocation,
payload traversal, creation of encoder errors, ownership handoff and delivery
supply contracts. The modeled traversal permits any representable sum of
nonnegative byte counts and assumes an unchanged size between passes. The
separate ownership checks below cover encoder destruction and transfer.

`ipc-array-traversal` checks the native `encode_array` loop by induction
over every permitted slice length. It verifies the array tag, the declared
child count and the exact source slot passed at each recursive call. This
holds for arbitrary slot contents, including repeated references. Both passes
therefore select the same children in order on an unchanged array. Either
pass can fail at any child and stops there. Invalid slices emit no header.
The process-array length limit used for rejection is derived from the native
heap limit on each word size. The calls that encode each child still supply
their own contracts for bytes and ownership.

The same proof checks native `encode_list`. It validates the requested
interval against the logical list size and checks the backing before
delegating to the array loop with the original offsets. Rejected bounds
or an unsupported backing emit no header.
For a list slice, the native encoder reads the tagged endpoints and routes
the exact interval to a direct array or a list. The traversal proof covers
both routes, including an arbitrary child failure. It also checks that a
wrong instance backing reports its class ID and that other rejected inputs
preserve the diagnostic.

`ipc-map-traversal` checks the map tag, declared entry count and the
sequence of calls to encode each key and value. On success that sequence
is exactly the first declared number of live pairs in the original backing
array, in slot order. A deleted entry contributes neither slot. A list
backing restricts the scan to its declared length. An unmatched last slot
cannot supply a pair. If a child rejects, the trace ends at that key or
value. If the backing is readable and all visited children succeed, a
shortage of live pairs is detected after the last complete pair. Child
encoding still supplies its byte and ownership contracts.

`ipc-smi` follows a tagged integer through the native IPC sizing pass,
writing pass (a whole message: the header {size, 0} and the tag after it,
`buffer_size()` the header plus the encoding), and either decoding (the
message constructor; the cursor ends at the header's length, no block) or
deallocation (the message freed once, nothing else). For every Smi on each word
size and every permitted starting encoder depth, the writer fits an envelope
of exactly the measured length. The decoder recovers the original value,
including its sign, without allocating a boxed integer. Decoding and disposal
each consume the whole leaf. The harness checks that no external owner is
registered and that only the message is released. Recursive container alternatives
have explicit unreachability assertions in this leaf proof.

`ipc-fixed-scalar` follows null, both booleans, doubles and boxed integers
through the same native passes. The roots occupy one wire byte and decode to
the corresponding root of the receiver's image. A double or boxed integer
occupies nine bytes. Integers in the receiver's Smi range become Smis.
For other integers and for doubles the proof checks the value passed to the
box allocator, the returned object and the allocation-failure status. Every
non-NaN double must preserve its bits, including the sign of zero. A NaN must
remain a NaN. Deallocating the message frees it once and no block. The separate `boxed-allocation` check follows the native
constructors from a fresh raw reservation (or exhaustion) through the class
header and numeric payload.

`internal-string-allocation` checks the native string constructor for every
permitted internal length. It requests one word-aligned reservation containing
the header, payload and trailing NUL, propagates exhaustion, and initializes
the class, length, hash sentinel and terminator.

`external-blob-allocation` checks the native constructors used for external
IPC strings and raw byte arrays. It supplies the caller's block, including
the extra terminator byte for a string, and follows finalizer registration
through the native queue append and header flag update. It covers borrowed
and owned blocks, an empty queue or a queue with a prior node, and failure
of either the raw reservation or the nothrow finalizer allocation. The byte
array uses the decoder's `clear_content=false` path. A symbolic payload
index checks preservation of every input byte. A call that fails leaves no
reserved header, and the finalizer node of a refused reservation is deleted
(the harness defines the node's destructor and counts). These checks assume
that raw reservation returns fresh storage of the requested size or reports
failure.

`ipc-tree-disposal` (retired by branch ipc/prove-assumptions) checked the
recursive disposal walk of the old format against a description of one
complete IPC value, and the native writers' lemmas producing that
description. The walk is gone: MessageDecoder::deallocate frees the blocks
of the message's table without reading the encoding ("The message
format"), so neither the description nor its assumption `ipc_length` is
needed.

`ipc-cardinal-wire` checks both passes of the native cardinal writer for
every unsigned machine word. It verifies the payload and continuation bit
of each byte, the absence of redundant leading zeros, and the exact extent
of the write. The native reader then recovers the word from that buffer.

`mailbox-delivery` checks the native system-message enqueue with symbolic
word-sized counters, sizes and limits on ILP32 and LP64. Its FIFO starts
empty or with one prior tail. Its reply grant set has capacity zero, one
or two and may require allocation. Rejection preserves the links, counters
and grant membership. Success publishes all three before releasing the
mailbox mutex.

`mailbox-removal` checks native peek, readiness and removal on ILP32 and
LP64. After the first successor, the outgoing link and cached tail are
symbolic. The proof checks that removing the head preserves both, so the
suffix can have any length. System messages refund the
exact encoded size and count, including the restricted sender's charges
when applicable. An owned notification returns to its notifier with its
queue flag cleared. An abandoned notification or a system message reaches
destruction after unlinking. The check observes the links and counters at
mutex release. It assumes valid starting charges and models the mutex and
system payload cleanup.

`scheduler-delivery` checks the direct and system routing bodies from
`scheduler.cc` with the native enqueue and grant code. It observes lookup,
wakeup, locking, termination decoding, shutdown and calls to delete through
contracts. Direct routes cover
present and absent destinations, old grants, same-group and boot-process
exceptions, and mailbox or grant refusal. System routes cover delivery to
the boot process, a full boot mailbox and consumption without a boot
process, including the decoded termination value. Since wave 8 a
process's TERMINATED or SPAWNED notice is refused on either route before any
lookup, delivery or decoding, and the scheduler's own notices take the
system route directly (send_system_message, as terminate_process and
spawn call it). Every unqueued message
reaches one delete. Destruction of the encoded payload remains a separate
obligation at the scheduler boundary. The receive-path VeriFast proof
checks the destructor and deallocation walk given the IPC encoding and
block-ownership assumptions described below.

`byte-array-neuter` checks the concrete sender-side detach operation and
the heap's external-memory counters. Given an owned raw external array
whose length is charged to the process, the operation returns its data
pointer, clears the sender's address and length, and subtracts exactly
that length from current external memory. Lifetime allocation accounting
and the object header are preserved.

`byte-array-ownership` proves `ByteArray::has_owned_external_memory` from the
byte-array layout and finalizer flag. An external array is eligible for
transfer exactly when the active-finalizer bit is set. The shared flag
accessor also handles a forwarded header when given a valid destination.

`ipc-byte-array-visit` checks one visit to an owned external byte array
with any valid number of prior transfers and copies. The reference can be
absent from the transfer table or appear in any occupied slot. The sizing
and writing passes agree on the representation, reservation count, byte
charge and emitted length. A first visit records the original pointer.
A repeat copies up to 128 bytes inline, or records a fresh allocation for
a larger payload. The checks cover size and table limits, allocation failure,
preservation of prior entries and the sender's ownership before publication.
The blob-accessor proof supplies the original backing object, base address
and length for a direct byte array. Allocation and the two payload memcpy
sites supply contracts. The copy observer checks both addresses, the byte
count and an arbitrary byte. The visit proof checks the arguments and order
of the field writes. `ipc-array-fields` checks the native writers against
those operations and reads back the tag, length and pointer from a buffer
of exactly the specified extent. Publication and teardown are covered below.

`encoder-handoff` starts with the encoder's copy and transfer tables
populated with distinct owners, up to the native limit of eight entries in
total. It checks the message constructor, transfer order, finalizer-clear
calls and destruction of the writing encoder. Aborting releases the main
buffer and each copy. Publishing gives the message the buffer and leaves
the external blocks for the receiver. The table check observes detachment
and finalizer clearing at their call sites. `byte-array-neuter` checks both
operations on a concrete tagged byte array.

`ipc-transferred-array` follows one owned external byte array from its
size pass (one tag byte, one external, `buffer_size()` the header, the
table entry and the tag) into a buffer of exactly that size. It checks the
header finish() writes ({1, 1}), the tag, and that read_block hands out
exactly the array's bytes and length as the table's only block (a second
read_block is refused), then checks the writer-abort and message-disposal
paths (the block freed before the buffer, refunded once). Native storage release and external-byte
refunds are observed through contracts. The heap accounting operation has
its own proof above. For general nested messages, connecting the traversal and
cleanup contracts to the bytes and owners produced by both passes remains open.

The `encode-error-body` target checks the host-configured primitive on LP64
and ILP32. Its traversal contract summarizes construction and encoding by
an arbitrary attempted output size and arbitrary contents. Success requires
the size to fit strictly below the native buffer capacity. For a successful
result allocation the harness checks the source, destination and length of
the libc copy and observes an arbitrary byte under the memcpy contract.
The symbolic allocator supplies disjoint storage. Recursive encoding and
legacy stack enumeration still need proofs.

The [native visitor dispatch proof](../harness/visitor_dispatch.cc) checks
every immediate integer and all 16 heap tag patterns. A supported tag
forwards the original reference to exactly one matching callback. GC and
reserved tags reach the VM fatal handler before any callback. Heap references
are assumed to point to a readable header. The [scalar encoder proof](../harness/encoder_scalar.cc)
follows the same dispatch through the actual scalar callbacks. It checks the
integer value, the full binary64 payload, and the byte markers for the three
distinct null and boolean roots at the writer boundary.

Frama-C/WP checks the [string prefix selector](../../../src/encoder_string_prefix.h)
on both word widths. Strings of up to 255 bytes keep their full length. For
longer inputs, the backwards scan stops at zero or the last non-continuation
byte at or before index 255. The proof covers malformed byte runs, read bounds
and termination. The visitor's payload emission is exercised by the host
object-encoder test.

The collection proof checks the native list-field validator and the shared
array/list traversal. The validator accepts exactly an array backing and a
tagged size from zero through the backing length. Given a validated size,
the traversal announces that size and passes at most ten original children
to the next level in order. The depth guard writes null at level 16 and
suppresses output when the buffer is already full. The harness checks the
arguments to the separately proved wire writers and models recursive child
dispatch as a read-only callback. The class dispatch and fallback in
`visit_instance` remain outside these checks.

The stack-frame callback proof uses induction on the number of frames delivered.
Its input is a stable count and a sequence numbered from zero. The
[format-2 walker proof](../harness/v2_frame_walk.cc) establishes that sequence
for a valid packed frame layout and a stable skip setting. A count-only call
reads the frame top. During enumeration each step advances the index by one,
reports the suspended instruction’s successor for a recognized opcode or reads
the corresponding saved return offset, and stops at the announced count.
The proof assumes a live stack, readable bytecode below the format-2 size
limit, and offsets representable in the callback's integer type. The legacy
walker still supplies its sequence by contract. The callback checks the emitted
count after each frame and the encoded index and bytecode offset. Long traces
retain the first 33 and last 67 frames on the host, or the first 13 and last
27 under the FreeRTOS policy. The latter check selects the production limit
in the ILP32 harness and uses host headers.

The notifier checks (`run.sh --quick event-notifiers`) assume that an open,
correctly tagged proxy points to a live native object of its declared type.
The harness models the outcomes of the event-source update and deletion
methods. Their locking, notifier lifetime and scheduler effects still need
proofs.

The read-state check includes the native `EventSource::read_state` and
the `Locker` constructor and destructor. It models mutex entry and exit,
allowing independent updates at both boundaries. On LP64 every uint32
mask fits in a Smi. On ILP32 an exact nonnegative result requires a mask
at most 0x3fffffff. The native timer constructor starts at zero and the
timer event callback sets only bit zero. The read proof covers arbitrary
32-bit masks in the release configuration and checks the numeric result
when representable.

The format-2 loader obtains the method table from the program's last
literal. ESBMC checks that `v2_last_table_literal` handles missing and
empty lists and selects the final slot only when it contains a heap object
with the byte-array tag. This assumes a readable literal list and valid
object headers. The object model verifies how `ByteArray::Bytes` obtains
the pointer and length of an inline or external payload.
`v2_read_table_literal` rejects lengths below 16 before reading memory.
Given the advertised bytes, it accepts exactly the TMT2 marker, matching
bytecode length, nonzero 24-bit count, and a size of 16 + 4 × count bytes.
It returns a view starting immediately after the 16-byte header.
Every accepted count fits a tagged integer and every current and lookahead
record used by the loop fits inside that literal. For each current record,
ESBMC checks `v2_check_header` against the five canonical kind bytes and
their sizes from format note 21. A successful check places the header at
the expected offset, leaves room for a body, and accepts exactly the receiver
intervals allowed by that kind; every entry but a block's must be odd (the
header's u16 fields are then 2-byte aligned for the core's aligned loads).
The proof covers rejection of invalid positions, kind bytes, even entries
and receiver intervals on LP64 and ILP32.
ESBMC also checks `v2_next_header` for an arbitrary four-byte record, header
kind and legal current entry and image length. Every successful call locates
the exact header strictly between the current and next entries. A rejected
pair has the corresponding bad-entry or empty-body result. The backing
memory must be readable for the advertised lengths.

Frama-C/WP verifies the same validation loop compiled by the VM
(`src/v2_validate_records.h`) against those helper contracts. For every
permitted count the loop terminates and accepts exactly the record
sequences specified in `loader/records.c`. The first header starts after
the four-byte tag. Each header is canonical (including the odd entry) and
every method has at least one body byte before the next header or the end
of the image. This gives
strictly increasing entry offsets. Run `run.sh --quick v2-table` to
check the loop and its native helpers on both word sizes.

After validation, `V2MethodTable::install` borrows aligned records and
copies unaligned records into owned storage. ESBMC checks an arbitrary
byte of any permitted record count, the bytecode view, optional
allocation-failure reporting, and release of owned memory on failure or
destruction. The new table starts unverified. After `mark_verified`,
`runs_verified` admits a process only for a verdict of its own policy:
an untrusted process only for a table accepted under the untrusted rules
and table, a trusted process only for one accepted under the trusted
ones (exact match since 2026-11-26; before, an untrusted verdict also
admitted a trusted process, which the verified loop must not do now that
it gets the process' own policy table; mutants
v2-table-install-untrusted-verdict-trusted and v2-table-install-any-verdict). The harness models libc's
`memcpy` at the observed byte and checks the copy extent and separation.
It models the null outcome of nonthrowing scalar allocation explicitly
and invokes the native destructor before releasing the table storage.
ESBMC also checks the body of `V2MethodTable::compute` against the
separately verified helper outcomes. The source image must pass the TBC3
tag and size checks and be 2-byte aligned before literal selection. The
reader receives the selected inline or external payload. Installation receives exactly the
image, record pointer and count passed to successful validation. The
caller gets the installation result, and only allocation failure sets
the optional out-of-memory flag. Diagnostic output is outside this proof.
The validity and lifetime of the program heap and its backing storage and
the allocator and libc contracts remain assumptions.

The object model reads built-in class IDs through the rendered body of
`Program::class_id`. ESBMC checks all 23 native named getters against their
indexed slots and checks the ten aliases used by the proof model against the
native getters on both word widths. The loader still supplies the invariant
that the table holds tagged class IDs consistent with the program's objects.

VeriFast also checks the C++ eligibility decision used by `add_finalizer`.
An object qualifies for an ordinary Toit finalizer exactly when it is an
instance, has a class ID different from the program's map class ID, and
cannot be decoded as a string or byte-array view. The decoder proof gives
the exact length on success and models failure for malformed views and
excessive nesting. Consequently, a malformed wrapper can pass this
eligibility check. The primitive handles maps separately for weak-map
registration.

For each writable, non-forwarded header in the heap model, VeriFast checks
the C++ store that sets or clears the flag. Both operations are idempotent.
The stored word changes by exactly 32 when the flag changes. The class ID,
tag, object fields and all other objects survive the update. Registration
changes the header only after the native queue helper reports success.
Removal first unlinks the registrations and then clears the header. The
queue helpers' contracts carry no permission to modify any VM object.

The native `finalizer-header` check exercises the C++ accessors on every
Smi-tagged header word. Reading the flag through a forwarding pointer gives
the flag of its destination. Setting or clearing the flag on the destination
preserves every other header bit and the forwarding pointer. The decoder
still assumes that clearing the flag returns ownership of an external block.
That obligation also depends on the finalizer queue and the collector.

Callback registration selects the weak-map or ordinary allocation and checks
for allocation failure before inserting a node. VeriFast follows the
derived and base constructors that store the key, closure and owning heap.
The native `finalizer-prepend` check covers the empty queue and a queue
with arbitrary existing endpoints. Insertion makes the new link the head,
points it to the previous head and changes the tail only when the queue was empty.
VeriFast proves that these updates transfer ownership of the detached node
to the process heap’s queue. The inductive list records the callback kind,
key and closure of each node. Insertion preserves the order and ownership
of every previous registration for any finite queue length. The process
accessor contract identifies the queue owner with its embedded object heap.

The native `finalizer-queue` check runs the C++ delivery and removal code
with the intrusive FIFO and both concrete callback kinds. Delivery consumes
the first runnable callback, returns its lambda, deletes an ordinary
callback, and puts a weak-map callback back at the head of the registered
list. The harness covers an optional runnable successor and an optional
existing registration. Removal checks every pattern of matching keys and
callback kinds in a three-node list, including duplicates. It checks which
destructors run, both keys' header words, the surviving order and an append
through the repaired tail or empty anchor.
The unwinding assertion checks that the native traversal finishes within
this bound. VeriFast separately proves termination of the specialized C
loop for any finite registration list. At each iteration the unvisited
suffix shrinks by one. A match hands the detached node to the delete
contract. Otherwise the link is restored. The resulting list contains
exactly the registrations whose key address differs, in their original
order, with the correct tail or empty anchor.

The `finalizer-unlink-code` check compiles the original `src/heap.cc` and
the VeriFast loop from each target’s generated C with Clang at `-O1`.
The adapter uses the native link type for traversal and converts the link
to its owning node for the key read and virtual deletion. The check
requires identical bytes for the entire unlink method and rejects
relocations in either function section. This comparison covers all loop
iterations on the i686 and x86-64 check builds. It relies on the adapter’s
type mapping and the compiler. Release binaries and other architectures
need their own evidence.

Both `task_has_messages` and `task_receive_message` use the rendered body
of `ObjectHeap::has_finalizer_to_run`. Its read permission is for the head
of the process heap’s runnable queue, and the result is true exactly when
that link is non-null. ESBMC compares the emptiness decision with the
native queue for a symbolic head.

The main and spawn argument primitives use the rendered getters and clear
operations from `src/process.h`. Each getter reads its own encoded-buffer
slot. Clearing a slot requires write permission for that slot alone. The
two pointer-taking setters in `src/process.cc` require an empty slot and
preserve ownership of the supplied encoded message and its external blocks.

The receive proof now calls the rendered `ObjectHeap::next_finalizer_to_run`
with ownership of both callback queues. From a nonempty queue it returns
the first closure and preserves the remaining runnable callbacks in order.
It prepends a weak-map node to the registered list or passes an ordinary
node to native deletion. A direct call on an empty queue reads the program
null root. The FIFO proof covers any finite suffix and restores the anchor
when the last node leaves. ESBMC compares the link updates and the
conversion back to the containing C++ node on both word sizes.
The receive precondition requires that queued closures are valid references
in the current VM heap. Establishing this across GC, dynamic dispatch of
`keep_after_callback`, native deletion and the program null root accessor
remain trust boundaries.

VeriFast checks the native `roots_do` bodies for ordinary, weak-map and VM
finalizers. Given a visitor that forwards a reference in place, each
callable node hands it the key slot and then the closure slot. A VM node
hands it only the key slot. The proof records slot addresses, so it also
checks the order and visit count when both fields hold the same reference.
The rendered `RootCallback::do_root` passes a length of one.

The native `finalizer-roots-test` CTest runs the heap’s traversal with up to
two callable nodes and one VM node. Either callback can be absent,
registered or runnable, and either kind can come first. The visitor checks
slot identity, writes distinct replacement values and checks that the
updates survive the traversal. A separate ESBMC attempt reported a null
dereference in the runnable iterator on ILP32. The compiled test passed
all 36 queue configurations on i686 and x86-64. The model-checker result
remains unresolved. The concrete collector’s forwarding map and traversal
of queues of arbitrary length also remain open.

The C++ primitive failure path also verifies its shared error decoding on
both word widths. An immediate selects a slot in the program root table.
An unused immediate selects `INVALID_ARGUMENT`. A marked heap pointer
recovers the original heap-tagged address. VeriFast checks the table read
against the loaded program's root array and carries this result through
the retry loop. ESBMC checks the native decoder for every marked word and
arbitrary root values, including the named error accessors. This still
assumes that the loader supplied a live program with initialized roots.

The encoding module (`tison_decode`: the decoder
verified, its glue not rendered) is denied to untrusted programs.

Since wave 7 every one of the 150 also has its retry classification
(CONTRACTS.toml `[prim_retry]`, "The retry obligation"), the 106
Rust-verified ones for their C++ primitive, which runs when the port
declines: that C++ is reachable by untrusted programs too (the
concat_strings overflow of "Findings" was in it). Their C++ bodies are
otherwise contract-only, except (wave 8) read_uint_big_endian and
read_uint_little_endian: VeriFast-verified (`prims/read_bytes.render`:
every read inside the blob for any width and offset, no overflow or
lossy conversion but the modular ones the C++ means, `oom_clean`), and
(wave 9) read_int_big_endian, read_int_little_endian, byte_array_replace,
put_uint_big_endian, put_uint_little_endian, put_float_32_little_endian,
put_float_64_little_endian, byte_array_at_put and byte_array_is_raw_bytes
(`prims/read_bytes.render`, `prims/byte_array_access.render`,
`prims/put_bytes.render`, `prims/put_float.render`). Memory safety of the
C++ behind the 106 ports: 64 VeriFast-verified, 42 contract-only
(`metrics.sh`; 62 and 44 before branch proofs/primitive-leftovers, 44 and
62 before wave 12, 17 and 89 before wave 10, 8 and 98 before wave 9), all
42 unreachable from untrusted code (proved in Verus; below), leaving none
(2 before branch proofs/primitive-leftovers, 10 before branch
prims/trust-round, 28 before wave 12, 55 before wave 10). Wave 10 added byte_array_new,
array_expand, string_at, string_add, concat_strings, string_slice, the
eleven boxed-double float primitives and ten integer primitives
(`prims/allocating.render`, `array_expand.render`, `string_at.render`,
`strings.render`, `float_ops.render`, `int_ops.render`). Wave 12 added
nine integer primitives (`prims/int_bits.render`), the four raw float
conversions (`prims/float_raw.render`), string_from_rune
(`prims/string_from_rune.render`), blob_hash_code and
hash_simple_json_string (`prims/blob_hash.render`), string_length and
json_skip_whitespace (`prims/blob_helpers.render`).

### The reachable contract-only fallbacks (wave 12)

None since branch proofs/primitive-leftovers (the last two rows of the
table below: proved, see the end of this section). Before, the 2
primitives behind Rust ports whose C++ an untrusted program can
reach and that had no body proof (both only after an allocation that
did not fit, `NeedsGc`), grouped by what blocked each (the
fallback conditions are "When the C++ behind a port runs" below). Since
branch prims/trust-round byte_array_at, byte_array_length and list_add
are no longer among them: their ports never fall back (the opaque byte
arrays read through their tag and length words; list_add's large-array
backing in Rust, with a bound on the nesting that the C++
`Interpreter::fast_at` lacked until branch fix/fast-at-depth (it now gives
up after 8 nested vectors): a deep chain of large arrays made by a
program's own library overflowed the native stack, a VM crash; regression
tests tests/sandbox/cli/large-array-chain-main.toit and
tests/large-array-depth-test.toit). Nor are blob_equals,
blob_index_of, compare_simple_json_string, size_of_json_number and
string_rune_count: their ports take a byte array a transferring send
neutered (raw bytes of length 0 at a null address, and empty slices of
one) as the empty blob, as the C++ decoders do (`BlobArg::Empty`), fail
for a resource proxy as the C++ decoders do, and fail with OUT_OF_RANGE
for a count above MAX_SMI, which no blob reaches (the C++ made it a smi
unchecked). In the table the first four rows are theirs (their C++ stays
unproved, but no untrusted program reaches it); the last two remain:

| Blocker | Primitives |
|---|---|
| a loop over the blob's bytes with a C library call or a helper not yet rendered: `memcmp`/`memchr` contracts, `String::compute_hash_code_for` (a uint16 modular hash: the narrowing of `31 * hash + byte` to uint16 needs a `truncating` rule for int to uint16), `String::equals`; with an opaque argument (the ports' only fallback) the proved decoders give the bodies an empty blob or fail | blob_equals, compare_simple_json_string |
| `static const` locals (no rendering rule; its loop is over pointers into the blob) | size_of_json_number |
| intrinsics: blob_index_of's SSE loop (x86-64 hosts) | blob_index_of |
| reads outside the blob by design: string_rune_count's word-sized aligned loads read the bytes before and after the blob in the same word (they cannot fault, AddressSanitizer builds count byte by byte); the model has no chunk for them | string_rune_count |
| VeriFast's floating point (no double-to-integer conversion, uninterpreted comparisons) | ~~number_to_integer~~ (proved, below) |
| `__builtin_mul_overflow`, and the parity of a product through the modular conversions to a word and to an address | ~~smi_multiply~~ (proved, below) |

Branch proofs/primitive-leftovers proves the last two
(`prims/checked_conversions.render`, run.sh `checked-conversions`, both
widths): what VeriFast cannot express is one conversion in each, now a
function of its own (the C++ otherwise unchanged, the same results):
`double_to_int64` (the range check and the cast: `!(value >= (double)
INT64_MIN && value < (double) INT64_MAX)` is the old test for every
non-NaN value, and NaN is checked before) and `smi_product` (the tagged
product with `__builtin_mul_overflow`). They are rendered
`checked-by=JOB`: VeriFast uses the contract, as for `trusted`, and the
ESBMC job JOB (fast tier, both widths, ../harness/double_to_int64.cc and
smi_product.cc) proves it against the body for every input: one symbolic
double (all bit patterns, the solver's floating-point theory) or two
symbolic words, no loop, so no bound. double-to-int64 proves more than
the contract (no undefined cast; success exactly for [-2^63, 2^63); the
value truncated toward zero; no write on failure); smi-product proves
the contract (no undefined behaviour; on success a smi; no write on
failure). That the product is the exact one (`CXXV_SMI_PRODUCT_EXACT` in
the harness) is not proved: it relates the builtin's word-sized product
to the exact double-width one, an equivalence of two multipliers, which
gave no verdict for 32-bit words in 10 minutes (the default solver) or
15 minutes (Z3); VeriFast's contract does not need it, and the other proved
fallbacks do not prove which integer either. run.sh checks that every
`checked-by` names a job of both widths (`checked-by`). Mutants:
checked-conversions-smi-verdict, checked-conversions-box-twice (VeriFast),
double-to-int64-range, smi-product-tag (ESBMC). Both primitives' retry
rules are now proved (CONTRACTS.toml `verifast`).

### When the C++ behind a port runs (wave 9)

For an untrusted process the core calls a port first, and its C++
primitive only when the port returns `NotPorted` or `NeedsGc`
(`rarrays.rs`: `op_primitive`, `rust_primitive_r` maps both to `None`,
then `cxx_primitive_v`, which collects garbage and retries in C++). The
port is called only where the policy's core arity table says the policy
resolves the primitive to the VM's own entry with the method's arity
(`PrimitivePolicy::initialize_core_arities`), so the arity mismatches and
the family guards of `prims::call` and the family dispatches are not
reached from `op_primitive` (every ported arity matches src/primitive.h).
Other routes to the C++ for an untrusted process: none on the default
paths (ProcessGroup::create and the registry's spawn verify an untrusted
format-2 table under the untrusted rules, so it runs on the verified loop;
the checked loop, `machine.rs` `op_primitive_cold`, calls C++ for every
primitive but runs only unverified tables, never an untrusted process's).
Format-1 untrusted programs, which would reach every C++ primitive on the
C++ interpreter, are refused by every build (the host opt-in
`-Xuntrusted_format1` / `TOIT_UNTRUSTED_FORMAT1=1` was removed).

Per primitive (read from verified/core/src/prims/{ints,array,blob,float}.rs
and the allocator, `ffi.rs`; no port allocates twice, and every `NeedsGc`
follows the one failed allocation, so the heap is unchanged):

| Falls back | Primitives | When |
|---|---|---|
| never (45; 35 before branch prims/trust-round) | smi_mod, smi_shift_right, smi_not, count_leading_zeros, popcount, object_class_id, the 5 smi and 5 large-integer comparisons; array_length, array_at, array_at_put, array_replace, rebuild_hash_index, list_add; string_hash_code, string_raw_at, string_compare, int_vector_equals, byte_array_is_raw_bytes, byte_array_length, byte_array_at, byte_array_at_put; string_rune_count, blob_equals, blob_index_of, compare_simple_json_string, size_of_json_number; float_sign, float_is_nan, float_is_finite, the 5 float comparisons, compare_to, min_special_compare_to | no path returns NotPorted or NeedsGc (no allocation; results in the smi range; an opaque byte array read through its tag and length words, as the C++ reads it; list_add's large-array backing in Rust with at most 8 nested vectors, else INVALID_ARGUMENT for the Toit code) |
| only when an allocation does not fit (NeedsGc) | the other integer operations (a result outside the smi range: a large integer), every float operation that returns a double (number_to_float, raw_to_float, raw32_to_float, arithmetic, sqrt, rounding), float_to_raw, number_to_integer (a large result), float_to_raw32 (ILP32 only), array_new, array_expand, string_slice, string_from_rune, string_add, byte_array_new (also every ByteArray above 2^30 - 1 bytes on ILP32, and an external one the process limit or malloc refuses) | the new-space allocation, or the external blob's, fails |
| copy-on-write or opaque byte arrays (NotPorted) | byte_array_replace, string_write_to_byte_array, put_uint_big_endian, put_uint_little_endian, put_float_32_little_endian, put_float_64_little_endian | a destination that is a CowByteArray_ not yet copied (a byte-array literal, or a slice of one: `LITTLE-ENDIAN.put-uint16 #[0, 0] 0 1`), or opaque (below); the source of byte_array_replace and string_write if opaque |
| opaque byte arrays (NotPorted) | blob_hash_code, json_skip_whitespace, hash_simple_json_string, read_int_big_endian, read_int_little_endian, read_uint_big_endian, read_uint_little_endian (these four also NeedsGc for a large result) | a byte array the model has no bytes for (`view.rs`: external with another tag than RawByteTag, or RawByteTag with a null address); since branch prims/trust-round only the latter, a byte array neutered by a transferring process_send (address null, an empty blob for the C++): the ports fail for another tag (resource proxies; mapped files only from a program image, which is refused since wave 11) as the C++ decoders do |
| other | concat_strings | a malformed StringSlice_ among the parts; a sum above MAX_BLOB_LENGTH (ILP32: 2^30); the result's allocation (NeedsGc) |
| | string_at | a byte of 0xf8 or more, or a lead byte whose sequence runs past the end (invalid UTF-8: a concatenation of a StringSlice_ that cuts a character, which a program's own library can make, is such a string; the C++ is proved since wave 10, `prims/string_at.render`) |
| | string_length, json_skip_whitespace, string_add | a string longer than MAX_SMI (unreachable: the heap model bounds byte arrays, not strings, abs.rs) |

The program-level checks (a builtin class of the program without the tag
the port expects: ints.rs, float.rs, array.rs, blob.rs) decline for every
input of a malformed program, never for a compiled one. Since wave 11 the
verifier refuses such a program (`V2Verifier::builtin_classes_error`), so
these declines are unreachable for untrusted programs too.

What the C++ then does with an opaque byte array (the paragraph before
branch prims/trust-round; since then the ports reject a proxy or a
mapped file themselves, as below, and the four byte_array_* ports read
the tag and length words, so the C++ runs only for a neutered array in
the blob primitives): the primitives that
decode it as a Blob or MutableBlob (all of the opaque rows but the four
byte_array_* ones) reject a proxy or a mapped file in the proved decoders
(`blob/byte_content.render`, `blob/mutable_byte_content.render`: an
external byte array other than RawByteTag is not a blob) before their
body runs, and a neutered array decodes to an empty blob (null address,
length 0); so for an opaque argument their bodies run only on an empty
blob. byte_array_at and byte_array_length read a mapped file's bytes
(MappedFileTag; not proved: the model has none), byte_array_at_put and
byte_array_is_raw_bytes are proved (`prims/byte_array_access.render`).
Wave 10 looked for the mapped files: no C++ of this tree makes a byte
array tagged MappedFileTag (`set_external_address<T>` writes `T::tag`, and
no class declares `TAG(MappedFile)`; the flash registry's proxies are
RawByteTag over memory the process does not own; a snapshot's external
byte arrays are read as RawByteTag, objects.cc). The tag is only read
(byte_array_at, byte_array_length, the GC, interpreter_core.cc). So the
unproved branch runs only for a byte array a program image brings with
that tag word, and the program-heap walk (src/verifier.cc `walk_heap`)
checks an external byte array's address range, not its tag. Whether a
raw (not snapshot) image can be an untrusted container and carry another
tag word, a mapped file's or a resource proxy's, was not established in
wave 10 (for the lead: a proxy tag would make the C++ take image bytes for
a native struct). Wave 11 established it: a flash image can (it is
installed word for word; the format-2 conversion accepted any other tag,
or a null address, as an opaque object), and since wave 11 such an image
is refused at install ("Findings", wave 11). So the MappedFileTag branch
of byte_array_at and byte_array_length is unreachable for untrusted
programs, and the opaque byte arrays of the table above are resource
proxies and neutered arrays only.

Consequences. The C++ behind the 35 "never" ports does not run for an
untrusted process on the default paths, so it needs no proof for the
sandbox; it still runs for trusted format-1 programs (the C++
interpreter), so it can leave the f2 firmware only together with them
(`-Xuntrusted_format1`, the other route, was removed;
verified/core/OBLIGATIONS.md, "Ports
that never fall back", says what else that needs). Now a proved fact
(branch core/ports-never-fall-back): `prims::never_falls_back` is the
list (the 35 of the table, none added or removed by the check against
the code), `prims::call` ensures that they complete in Rust and
`rarrays::rust_primitive_r` that they do where the policy gate passes,
with the method's arity the verifier's arity of the primitive; that
this is the port's arity rests on src/primitive.h (the gate's table and
the C++ entry's arity check) and the layout check, both trusted already.
The plan was:
(1) each family dispatch (`ints::dispatch`, `array::dispatch`,
`blob::dispatch`, `float::dispatch`) and then `prims::dispatch` and
`prims::call` ensure `index == I && a.n == k ==> !(r.0 is NotPorted) &&
!(r.0 is NeedsGc)` for the 35 indices; most bodies give it directly
(cmpop and array_length/at/at_put already ensure `!(r.0 is NotPorted)`,
object_class_id `r.0 is Success`; NeedsGc is excluded wherever the
per-primitive `core_contract` has no OutOfMemory branch), the integer
ones need `int_res` to ensure `smi_in(x) ==> r.0 is Success` and range
lemmas (trem, `>>`, `!`, clz and popcount at most 64), string_compare and
string_raw_at need `blob_or_fail` to forward blob_arg's
`mode == STRINGS_ONLY ==> !(r is NotPorted)`; (2) an invariant of the
core's environment that `core_arities[i]` is 0 or the port's arity plus
one (supplied by C++ today, trusted), so that `rust_primitive_r` returns
`Some` for them. The other 71 ports fall back as the table says; for
those the C++ is reachable by untrusted programs and its proof matters:
wave 9 proved the readers' and writers' C++ (the byte-array rows above:
the cheapest to trigger, a byte-array literal suffices, and the ones that
write memory at offsets the program chooses).

### Young-space allocation

The proof in `heap/semispace.render` covers the original C++ bodies of
`SemiSpace::try_allocate`, `SemiSpace::allocate`, `SemiSpace::flush` and
the end-sentinel helpers. Given ownership of the unused range of a
word-aligned chunk, a successful call hands out the requested prefix,
advances the allocation pointer by its exact byte length and stores a null
sentinel in the next word. The remaining words retain their contents.
An exact fit fails because the sentinel needs its own word. The fast path
leaves the range intact on failure. The ordinary allocator refreshes the
sentinel when its active chunk is nonempty.

The [raw allocation proof](heap/young_allocation.render) follows this ownership
through `TwoSpaceHeap::allocate` and `ObjectHeap::_allocate_raw`. For a
positive word-aligned request that fits with room for the sentinel, the
returned tagged pointer addresses exactly the prefix transferred to the
caller. The heap retains the sentinel and the remaining words. A miss
preserves the young allocation window. An ordinary miss returns null. On
a primitive retry the proof follows the production fallback into the
old-space allocator. A successful return transfers the old allocator’s
word permissions to the caller at the exact tagged address. Both paths
expose the same `raw_reservation` postcondition. A constructor can consume
the granted words while the allocator retains ownership of its cursor,
sentinel and metadata. The proof
retains the updated old-space window and the object-start byte or the
slow provider’s returned state. The proof now follows
`record_direct_old_allocation` through a relaxed atomic charge of the
requested size and a store of `NEW_SPACE_POINTERS` to the reserved object's
card. The address proof derives the byte offset from the published heap
base, extent, remembered-table base and installed bias. It assumes the
atomic operation’s semantics and ownership of that live byte. The [barrier proof](heap/remembered_card.render) checks the
native word-address writer and reader, including modular bias addition.
The reader preserves the byte and reports every nonzero value as dirty.

Given the unused words of a chunk, `update_base_and_limit` installs its
top and end, writes the sentinel and preserves the words above it.
For a fresh chunk inside the metadata range it also clears the object-start
table. `initialize_starts_for_chunk` verifies the exact byte count for
full and partial clears, including an empty suffix. The mapping from a
heap address to its metadata table and ownership of that table remain
assumptions. The proof also assumes that chunk-list emptiness agrees with the active range.
Establishing ownership of that range across chunk acquisition, collection
and reuse remains open.

For old space, the same sidecar proves that `OldSpace::use_whole_chunk`
reserves the last word for a null sentinel, charges exactly the usable bytes
to `used_`, and leaves the allocation range intact. With promotion tracking
enabled, it reserves the three-word header before handing out the remaining
range. The proof assumes ownership of the new chunk, enough room for the
accounting increment, and the contract of `PromotedTrack::initialize` for
the header and its card metadata. The `allocate_and_use_chunk` proof carries
that ownership through attachment and installation, assuming fresh pages,
a valid descriptor and the list attachment contract. The new list contains
the full chunk extent, including the sentinel, so the total reserved bytes
increase by the full page allocation. A page-provider failure
leaves the list, active window, charge and promotion track intact.
The [native installation check](../harness/old_chunk_install.cc) supplies one
page and runs the production list insertion, owner change, table initialization
and promotion-header writes on both word widths. A tracked installation must
return with the header’s start recorded and its card dirty. Clearing the
tables after installing the header erased both marks.

`OldSpace::allocate` transfers the requested aligned words from the active
range, including an exact fit, and leaves the remaining words intact. The
native `record_start` writes the low address byte to the object-start
table. When the range is too small, the proof checks the GC decision and
the order of the free-list and new-chunk calls. On the free-list path the
proof follows `allocate_from_free_list` through selection and installation.
Its input owns the free regions and supplies the relevant card metadata.
On success, the returned words come from the selected region. On a miss,
the active window is empty and the charged byte count reflects the flush.
The new-chunk provider still supplies a storage contract.

`old-space-retry` checks the release-build `TwoSpaceHeap::allocate` path
across a semispace miss. Only a primitive retry calls the old-space provider.
A successful retry charges the allocation once and writes the remembered-set
byte for the returned address. It preserves both neighboring card bytes.
The check includes failure of both providers and persistence of the
large-allocation-failed flag. It assumes the providers return aligned
reservations or zero and the remembered-set bias maps the candidate address
to valid card storage. The `process-array-allocation` check follows that
retry into array initialization. Removing the card mark fails at the initializer
entry. Passing an incorrect filler on either allocation path fails at the
returned array element.

`free-list-search` verifies the production old-space free-list insertion,
selection and flush for arbitrary chain lengths on both word widths. Insertion
prepends a chainable region to its size bucket and leaves the table intact for
short fillers. Selection detaches the first fit in the chosen bucket and
preserves the order of all surviving links. Flush relinquishes the unused
suffix, subtracts its exact extent from the charged bytes, clears the active
window and trims the active promotion record when present. The installer uses the same region predicate as the search. It owns every
word, including the header, size and successor. The native link accessor and
mutator read and write the third word. The provider passes the detached region to the installer,
which accounts for its full extent and calls the verified bump allocator. The returned reservation
and the remaining window are disjoint, including with a promotion header
and on an exact fit. The installer assumes room in the accounting counter
and valid card metadata. The native selection helper derives the accounting
bound from the incoming charged bytes plus the sum of every free region.
It proves the exact conservation equation across flush and search, including
the loss of a too-small suffix to walkable fillers and a search that finds
nothing. The selection contract identifies the exact region returned from the
post-flush buckets and the contents and order of every surviving chain. The
search starts at the highest nonempty bucket above the request’s bucket,
or takes the first fit in the request’s own bucket. Selection also establishes room for the payload and any promotion
header. The proof assumes
the active range is owned and accounted for and uses contracts for region
headers and promotion metadata. Mutations that drop a link or omit the
accounting decrement are rejected.

`free-list-region` exercises the native header constructor and link accessors
for symbolic word-aligned extents, including zero. It checks the tagged address,
the recorded size, the links and the boundary of writes to short filler regions.
`free-list-bucket` checks the native leading-zero calculation against all bucket
thresholds for every positive machine word.

`promotion-header` checks the production initializer with symbolic end and
predecessor, with valid table biases and every word position within a card.
It checks the class ID, tag, next pointer, end, dirty byte and object-start
byte. Recording the payload start updates that same byte or the adjacent
card, preserving neighboring metadata and the first payload word.

(No verdict on LP64: `gc-metadata-layout/LP64` gave no verdict in 3 h,
nor after the attempts of 2026-11-24, see "Two tiers", "No verdict"; ILP32
and the EC618 and ESP32 variants pass.) `gc-metadata-layout` checks non-embedded GC setup for arbitrary reported heap
bounds. Empty intervals and unrepresentable exclusive ends fail before
reservation. The OS model supplies a machine-word-aligned metadata reservation
or null, and can fail each commit. The bulk-fill
observer checks the destination, value and length. The layout proof establishes
the six table extents and their installed addressing biases. Using the mapping
published by setup, a write for any interior heap address sets the corresponding
remembered byte. An independently selected byte in any of the four committed
tables retains its value unless it is that byte.
`gc-metadata-access` checks the native word, card and overflow accessors for
every heap byte using those bounds and biases. The
[remembered-card check](../harness/gc_remembered_card.cc) follows a write
through a whole-chunk reset or a reset above a word-aligned live extent.
The raw-address and tagged array, instance and stack writers select the
same card. The last partially live card and cards outside the selected
interval retain their values. The C library fill is modeled at an arbitrary
observed byte after checking its entire destination interval. Setup must commit the four
eagerly mapped tables before initializing the page types and publishing the
singleton. Failed commits return the entire reservation. A duplicate setup
preserves the active mapping. Teardown withdraws all six table pointers,
preserves the heap heuristics setting, and releases the mapping once even
when called twice.

The EC618 and ESP32 variants follow native setup through chunk ownership
and destruction. They check each metadata slice for an arbitrary aligned
chunk of the published heap. ESP32 exercises all combinations of the heap
and metadata RAM flags, including the internal RAM prefix adjustment.

`gc-internal-ram-range` checks the production ESP32 internal RAM sizing
helper on ILP32 for every nonempty, representable interval of 4 KiB pages.
It checks the retained size in each metadata tier and the 108 KiB trim cap.

`gc-metadata-commit` checks the two lazy commits for a page-aligned chunk
within a covered heap. Given the reserved table layout, it checks both exact
2 MiB rounding intervals clipped to the reservation, including the mark
scanner's one-byte lookahead, and the fatal path on either commit failure.
`gc-page-type` checks classification for every machine word. A tagged address
inside the interval uses its page's recorded kind. Smis and outside addresses
return the unknown page type without reading the table. The OS reservation
and commit implementation and preservation
of table ownership across collections are separate obligations.

`gc-mark-roots` verifies the C++ marking visitor for arbitrary valid root
ranges. A previously unmarked heap reference enters the 128-slot stack or
is recorded for overflow recovery. The root slots retain their values.
The stack scanner filters the half-open bytecode address range, and the
weak-map rule uses the finalizer bit, instance tag and program map class.
The drain loop pops before enumeration and marks the object's post-visit
extent. Given a finite collection heap and returning enumeration and
mark-table operations, the drain terminates. Popping removes one queued
object, and pushing a newly discovered object consumes a previously
unmarked heap candidate. Every initially queued object has been scanned
when the drain returns. For an arbitrary finite path of enumerated strong
references from a marked root, if the marked objects on the path were
initially accounted for and previously scanned edges were marked, then
every object on the path has been scanned or the path contains an object
recorded for overflow recovery. Clearing the overflow flag preserves
those records. These statements concern the supplied roots and edges. `gc-object-roots` checks native enumeration for all ordinary
non-stack tags, including the exact array/instance slot range and the
active-finalizer callback.

`gc-stack-shrink` checks format-2 stack shrinking for arbitrary valid
nonempty stack storage on ILP32 and LP64, including an empty live slice.
It compares the native reserve calculation with wide arithmetic for every
signed method height, checks the source, destination and count of the move,
and checks the new length, top and unchanged execution metadata. Observing
an arbitrary word covers retained records, the unused gap, live slots and
every released word, including overlapping moves. This uses the libc
`memmove` contract and the pointer-word store contract proved by
`gc-stack-fill`, which proves termination for every valid fill count.
Using the native size dispatcher and sentinel test on the result, the shrink
harness checks the post-visit heap partition. The stack ends at the first
released word or its original successor. Each released word has a nonsentinel
header, advances the walker by one word and has no root callbacks. The
successor retains its original header, including a chunk-end sentinel.
The shrink harness also checks that the native scanner's base accessor points
to the first storage slot. Given that base and the retained bounds,
`gc-mark-roots` proves the scanner visits exactly the non-bytecode slots
in the half-open live range. `gc-stack-relocate` also checks visitors that
rewrite roots. For any supplied forwarding function, each visited slot
receives its forwarded value, bytecode pointers retain their original
values and the visitor sees the original references in order. The actual
copying collector must establish the forwarding callback contract.
The native `stack-gc-roots-test` checks the public scanner with a relocating
visitor. The `gc-stack-scan-entry` check follows the production
`Stack::roots_do` entry with a format-2 image. A damaged guard reaches
the fatal path before either shrinking or scanning. With an intact guard,
the entry passes the original top and image height to the shrinker and
dispatches the scanner on the resulting live slice. Its bytecode interval
equals the program table's half-open range and contains the frame marker.
This check assumes valid incoming stack storage and an aligned, readable
bytecode table.

For the host snapshot loader, `snapshot-image-layout` checks the image size
calculation for all signed header counts. Accepted sizes include all table
padding and program blocks. Each typed allocation from a valid aligned
cursor either fits in the external prefix or leaves the cursor unchanged.
`snapshot-bytecode-slice` runs the native byte-list reader and image
allocator with a symbolic input cursor, length and available capacity.
A successful result contains the exact payload and advances the input
past it. A truncated length, invalid payload length or exhausted image
produces an empty view and records failure. The copy uses the pointwise
libc contract.

`image-backing` checks the native aligned allocation for arbitrary sizes
and alignments, including rounding overflow and malloc failure. The aligned
payload and the last partially occupied page fit in the grant. The host
image retains the original owner and logical extent. Given an aligned
movable object outside the malloc grant, its tagged reference is outside
the published image. With a power-of-two POSIX page size and successful
protection calls, nonempty images request read-only access and restore write
access before releasing the original allocation. A second release of the
invalidated handle leaves it invalid. The debug targets also check both
fill ranges and the order of fill, protection and release. Process lifetime
and synchronization must keep the releasing handle alive while the image
is in use. Independent copies of a handle require a shared ownership
discipline at their callers.

`process-group-lifetime` checks the release decision with two exiting
members, an arbitrary representable prior teardown count and an optional
new member. `scheduler-teardown` exercises the native exit path with a
peer exiting while the lock is released. It checks that boot routing is
detached before destruction and the group survives through notification.
It runs the native GC wait before unlinking. The lock, condition variable
and destructor are modeled at their call boundaries.
`scheduler-spawn` exercises process quota and PID exhaustion, both
notification allocations, child allocation and notification rejection.
It runs the native encoder handoff and process setter with any permitted
copy count and up to one transferred external byte array. Its assertions
cover the sender's charge and finalizer flag, the child's argument slots,
and ownership of the encoder buffer on admission and refusal. The group
starts with zero or one peer. Child construction, notification delivery
and scheduling use contracts. Since wave 8 a rejected notification tears the
constructed child down (out of its group, destroyed outside the lock, the
notice released once) and leaves the arguments in the encoder; only an
accepted one schedules the child with its arguments.

The format-2 boundary represents the current task and its stack as
mutable process state. After a collection the caller must read both
pointers again. The `grow-stack-stale-task` regression retains the task
pointer across that collection and fails when it tries to use it.

The format-2 boundary owns four concrete header words for each stack.
VeriFast checks the native reads of length, top, frame top and bytecode
index, the writes of top, frame top and bytecode index, and the slot
address computed from a primitive argument's position. It compares the
header offsets and sizes against the compiled C++ constants for both host
word sizes. The native `stack-records` check described below covers the
same round trip.

The stack-growth proof takes a fresh format-2 stack with an allocated
header and initialized slot storage. The two copies preserve the frame
records and live suffix. The unused gap stays initialized, as required by
Rust's `StackMem` view, when the task publishes the destination.
The `grow-stack-missing-slots` regression removes the live-slot copy.
The `fresh-stack` check calls the C++ allocator for every length through
`Stack::max_length()` with a valid loaded class ID and a raw reservation
that can fail. It checks the slot range, header, guards and the address of
each primitive argument counted from the end of the array. It applies
the VeriFast fill contract at an arbitrary slot. The slot contains tagged
zero for format 2 and retains its incoming value for format 1. The `stack-records` check
writes and reads back every frame top and bytecode index that fits such a
stack (format 3: the frame top is a plain word, no finally records), and
checks all unaffected header words.

`initial-task-capacity` compares the process-group admission check with
the actual initial stack and task reservations for every class descriptor.
It covers both host word sizes and the smaller FreeRTOS page. The separate
`allocate-task` harness exercises native task and stack initialization
with two to six task fields, a symbolic task ID and a bounded young-space
window. It checks failure at either reservation, guard words, task fields,
the write barrier, the sentinel and when the ID advances.

`instance-allocation` checks every encoded instance size, a symbolic
class ID, and the exact-fit and insufficient-space paths. It checks the
arguments to `Utils::fill_words` and applies that function's VeriFast
postcondition at an arbitrary field. The native allocator writes the
class header and sentinel. An empty descriptor fails before reservation.
`task-all-fields` uses the same fill contract inside native task creation
for every representable task field count starting at two.

`scheduler-gc-barrier` checks native target selection for every process
state. It exercises two collectors with at most one cross-process barrier
owner and checks that their claims cannot overlap. It runs native FIFO
removal with an optional predecessor and successor, checks the repaired
tail and ready count, and runs the native wait with zero or one
spurious wakeup and an arbitrary nonnegative preemption count.
`scheduler-gc-scan` runs the native collection loop for a single registered
target and up to one running interpreter. It checks idle scans, an arriving
waiter, a barrier owned by a peer, and preemption with either acknowledgment
or timeout. A worker still running after a timeout must be skipped. The
production code claims and resumes idle and scheduled targets. Two wakeups
during the heap callback produce one ready entry on ordinary resumption.
The heap callback, OS calls and worker notification use observers.

`scheduler-gc-ownership` starts with the target owned by a collector,
an arbitrary requested and active priority, and an optional pending wake.
It checks each locked wakeup, priority change and competing claim preserves
the collector link. Release removes the link before queuing a runnable
process at its requested priority. A barrier waiter stays suspended.
These native checks supply the selected physical FIFO at the bucket lookup
and run the production FIFO operations. `scheduler-target-queue` separately
checks the actual scheduler array for symbolic priorities, including when
two priorities address the same bucket.

`scheduler-ready-dispatch` proves the dispatch loop for arbitrary finite
contents of all five priority queues. Given FIFO empty/pop contracts and an
initial count equal to the total length, dispatch returns the first process
in priority order, preserves the remaining FIFO order in each bucket and
updates the count. Empty dispatch returns null with a zero count.

`scheduler-gc-targets` proves queue construction for any finite registry.
It follows the group anchor and each group's null-ended membership list,
passes the barrier ownership flag to every claim and appends each admitted
process once in visitation order. It preserves the original membership
links. The input assumes a well-formed registry and a detached scheduler
link for each successful claim. Scanning calls the heap scan helper with the original
collection mode once per entry, returns the queue length and preserves the
links. Cleanup consumes the queue and calls resume in FIFO order for every
ordinary suspension. The proof assumes a well-formed claimed queue with a
representable length, a terminating scan that preserves its links, and
state observations under the scheduler lock. `scheduler-target-queue`
checks the native worker, group, member and queue iterators and FIFO
append and pop, including separation from the group membership link.

`scheduler-gc-workers` proves that the preemption loop visits every
worker in list order and sends one signal per interpreter bound to a
process other than the requester. Each pass replaces every worker's mark
with its membership in that request. Its returned count equals the number
of signals. Acknowledgment consumes the mark, decrements a positive count
once and wakes the collector when the count reaches zero. A late return
after timeout clears the mark with the count still at zero. The proof assumes
a stable finite worker list of at most `INT_MAX` entries, valid live process
pointers and a terminating signal operation that preserves the list and
interpreter bindings.

`scheduler-worker-handoff` follows one native worker-loop dispatch from
dequeue through return to the scheduler. Its interpreted process has the
untrusted policy. It also checks a trusted external runner. The fixture
includes a queued peer, an initial GC waiting for another interpreter, and
a collector requesting preemption during the unlocked execution callback.
One schedule runs the native cross-process collection to completion before
the dispatch returns. Its wait times out for a bound interpreter, and the
collector skips the running heap. At a dispatch barrier wait, the fixture
runs native target selection, scan and release over the subject's group.
The heap callback checks both worker bindings and the suspended state.
Assertions reject any call to ordinary GC suspension or resumption for this
worker-owned subject.
It checks publication and retirement of both worker bindings, elapsed CPU
time, skipped execution for pending signals, and routing of yields, kills,
termination and device halt requests. A previous dispatch leaves a method
pointer in the interpreter. Only a new run that returns preempted may read
the header for a sample. The fixture checks profiler activation bookkeeping
with no sampleable task. Interpreter and runner bodies, locks, condition
variables, profiler notification, ready notification and termination use
observers. The fixture stops the worker after that dispatch.

`gc-mark-queue` checks the native grey-mark, repeated-visit and overflow
operations with arbitrary existing mark bits and valid metadata storage.
It checks the one-bit change, the second mark bit on either side of a card
boundary, and the overflow recovery address. An overflow sets exactly one
card bit and records the earliest of the previous and newly queued object
starts, preserving adjacent bytes.

`gc-overflow-byte` checks the production bitmap scan with arbitrary starting
bits and arbitrary further overflows during each callback. It checks the
order and address of every selected card, immediate clearing before the
callback, same-pass handling of flags raised ahead of the scan, and
retention of flags raised on the current or an earlier card.
`gc-overflow-registration` connects the native overflow recorder to the
group scanner. Starting with any existing flags and valid recorded starts,
it registers two word-aligned objects in any order, including on the same
card. Both fall within the delivered scan intervals, every marked card is
delivered once, and its interval begins at the earliest recorded start.
The Frama-C target `gc-page-scan-wp` also proves by induction over a
sequence of arbitrary representable length that the production registration
update preserves every earlier discovery. For any of the eight cards,
its flag after the sequence is set exactly if it was set initially or an
event selected that card. Its start is the earliest of its initial valid
start and all offsets registered for it, including duplicates. The sequence
covers registrations between scans that clear flags.
This check observes intervals before object traversal. The per-card proof
supplies the traversal under its heap-partition assumptions.

`gc-overflow-card` checks the native per-card object walk. For any object
start in the scanned interval before the chunk sentinel, the walk inspects
that object and traces it and marks its post-visit extent exactly when it
is grey at inspection. Positive extents give the loop a decreasing
distance to the sentinel. The partition contract supplies a readable header
at each boundary, a zero header only at the sentinel, and sizes that
advance to a valid boundary without skipping an original object. Stack
visitation may shrink the current object. The chunk loop pairs each group
of eight cards with its metadata byte and drains the mark stack after
each group. `gc-mark-process` checks repeated passes over the actual
old- and young-space chunk lists. The proof nominates arbitrary chunks
in both spaces and permits deferred cards to exist while the overflow
flag is clear during a pass. The process returns with the queue empty,
the flag clear and no pending cards in the nominated chunks. Raising
the flag after a reset requires a first discovery, so another pass
decreases the number of unmarked candidates. This result assumes stable
chunk ownership, valid heap partitions, complete marking callbacks and
the correspondence between recorded work and physical bitmap bits.

`v2_gc` verifies the handoff from the format-2 interpreter to the scheduler.
Before collection it remembers the current task's stack and forwards the
malloc-failure and cross-process collection flags. Attempt three reports
allocation failure and preserves the VM state and epoch if reporting returns.
A primitive call consumes evidence that its argument stack was remembered.
The retry reloads the stack and runs the barrier again after collection.
The FFI proof reads the current task from the object heap and reads or
writes the task's stack pointer at the checked `Task::STACK_INDEX`.
The store that publishes a grown stack requires evidence that the task's
card was marked. The field accessors use the native `Instance::at` and
`at_put` bodies with permission for this one slot.
`gc-stack-barrier` checks the native barrier on both word widths for an
arbitrary aligned stack header and installed card mapping. Collector
semantics, scheduler synchronization, and OS reporting still use contracts.

`gc-process-roots` checks the addresses, lengths and ordering of the
ranges supplied by `ObjectHeap::iterate_roots`. Its callback visits
the task slot, the globals range (including length zero), and
each reachable external-root and notifier slot. The harness supplies
forward chains with up to two nodes of each type and a symbolic valid
global count. In `gc-current-task`, the callback writes a chosen task
address into the process root. The harness reloads that task and scans
its two fields through `HeapObject::roots_do`. Updating the stack reference preserves the ID,
and the native accessors return the selected task and stack whether
either, both, or neither moved. The harness supplies the forwarding addresses.
`gc-root-iterator` checks the mutable C++ cursors and the
local link updates that prepend a head or remove a registered node at any
position for both node types.
`gc-process-root-lists` proves that the production enumeration terminates
and delivers those same ranges, in order, for arbitrary finite forward
chains on ILP32 and LP64. The callback may update slot values while the
proof retains ownership of the list links. The global-count getter uses
the contract checked by the native harness. Establishing that all live
references have been registered at collection time remains open.

`gc-process-epoch` checks the production `Process::gc`, `ObjectHeap::gc`
and `set_task` on LP64 and ILP32. For an arbitrary starting epoch, each
completed collection increments the exported word once under the heap lock,
including wraparound. The check covers collection kind, counters, retry
state, full-collection limits and task publication. Lock primitives, the
two-space collection and space-size measurements use contracts.
The FFI predicate owns the exported epoch word and tracks its unbounded
count. VeriFast checks the native increment at every starting count,
including wraparound, and checks that publishing a task advances the
count exactly once. Both GC and task publication use this increment.

`gc-scavenge-clone` verifies both native specializations of
`ScavengeVisitor::clone_into_space`. Given a valid object size that fits
an int, aligned to a word, initialized source bytes, a valid allocation
window and the libc copy contract, the destination retains the original header and payload.
The original header then points to the destination, its payload remains
intact, and allocation failure preserves the entire original object. The
clone calls import the generated allocator contracts from `heap/semispace.gen.h`.
The young allocator leaves a sentinel after the copy. The old-space fast path
records the start, and the slow path retains the free-list or new-chunk
provider's outcome.
`gc-scavenge-roots` proves the native range loop terminates and visits every
reference slot in order, including empty ranges and repeated references.
The proof includes the single-slot helper. A reference outside from-space stays
unchanged. A forwarded object reuses its installed destination. A first visit
copies or promotes the object, falling back to young space when promotion fails.
The card byte and old-space collection request retain their initial values
unless a young reference or a failed promotion respectively requires an update.
For a distinct inventory of source objects and valid root values, the proof
owns each object's header word. It follows the native tag test and header
load. Both clone bodies establish the same tagged forwarding pointer that the
visitor consumes. Installing one entry preserves the other headers, so a
later alias reads the installed destination. For a chunk whose extent fits in the
address space, both native membership checks implement a half-open interval,
including when unsigned subtraction wraps below the start. The source test
also rejects every tagged integer. The relocation map records the address
returned by each first successful copy. The final array equals the result
of applying that map to every original slot. Exclusive ownership of each
copied header prevents distinct copied sources from acquiring the same
destination. Collection entry still supplies the source inventory and valid
chunk descriptors. The native visitor constructor derives both cached intervals
from those descriptors. For a borrowed destination chunk, the embedded semispace
constructor establishes the empty allocation window, writes its first sentinel
and preserves the remaining words. The empty source-list case is excluded by
the single-chunk lookup contract. The native owner setter publishes the supplied owner,
uses its page type, and invokes all four initializers. Given the table mappings,
the native fills reset overflow bits, remembered cards and object starts over
their exact slices. Clearing the owner preserves that metadata. For mapped chunks the page table receives one classification byte per page.
The two host targets both use the 32 KiB page size checked against the VM headers.
The native clear zeros one mark byte per eight heap words. The remembered-card
and overflow accessors derive their addresses from the published biases.
These proofs require aligned chunks and mapped storage with the expected
extent. The semispace proof uses the native object-start accessor for both bulk
initialization and single-byte allocation records. Its address-range test includes
the upper endpoint. The setup harness checks interior addresses against the
committed tables and checks lookup at their logical end. The native space constructor initializes the program, page
type and zero allocation bounds. The native semispace append sets ownership and
links the destination chunk. The same sidecar proves removal for an empty or
single-chunk space, including reclassification of the full page range. It also
proves that survivor transfer rebinds the descriptor, transfers the allocation
window, and clears the temporary space's bounds. The underlying list operations, the LivenessOracle
base constructor, and ownership of mapped memory still supply contracts. The allocator supplies storage, the placement of successful
copies in the requested space, and enough young-space capacity.
`gc-scavenge-alias` exercises the native root visitor on a three-word
object with repeated references. It checks promotion, fallback when old
space refuses allocation, and direct copying to the destination semispace.
A later alias in a different root range must reuse the forwarded object
and record a young destination on that range's card. The harness assumes
to-space can accept the survivor.

`gc-promotion-capacity` checks the production page calculation used by
`OldSpace::allocate_in_new_chunk`. For every request, preferred size, signed
expansion limit and tracking mode, it verifies exact admission and the chosen
page count. A successful request fits its object, the sentinel and, when
tracking, the three-word promotion header.

`old-chunk-expansion` checks the native expansion decision together with
the process quota calculation. It includes both space reservations and
external memory, even when their mathematical sum exceeds a machine word.
A stopped promotion or insufficient budget requests no pages. A provider
failure sets the malloc-failure flag. Success installs the admitted page
count and retries the original payload size exactly once. For a bounded
process the remaining allowance drops by the size of the entire linked
chunk. The check uses the space-size, installation and bump-allocation
contracts and assumes stable quota inputs during the call.

`gc-scavenge-drain` proves termination of the loop that alternates scans
of the destination semispace and promoted objects in old space. Either
scan can enqueue work in either space. The proof includes
`OldSpace::complete_scavenge` and its per-track walk. After flushing, it
detaches the original chain, selects the object's card before each visit,
advances by the post-visit size, and retires every detached header. New
promotions remain on the live chain for a later pass. Empty tracks report
no work. The old pass imports the generated `free_list.gen.h` contract for
`OldSpace::flush`, opens the concrete end word of the current header, and
recovers the trimmed range and the free-list update. The budget includes
occupied old payloads, unused bump space, free-list regions and retained
short fillers. Starting a scavenge flushes the untracked allocation window
before enabling tracking and preserves its capacity. The drain exits with
the physical track head null, satisfying the tracking exit condition. The old pass deducts each detached nonempty extent. A root
visit can transfer capacity to another region subject to the combined bound. The same proof includes the young-space pass over
a finite chain of chunks. Each empty chunk shortens the remaining walk. A
nonempty chunk advances its scan pointer and can append chunks. Remaining
young capacity is the sum of chunk ends minus scan pointers. The loop combines
this capacity with the old-space and external reserves. The iterator
reads its successor after the visit. A visited chunk stays drained and
the pass reports work if any visited chunk contained objects. The per-chunk
interface assumes the pending suffix survives allocation, visited chunks
stay drained, and the number of remaining chunks fits in an address word.
Providers must charge appended capacity against the available reserve. The native `gc-promoted-track` check covers track initialization,
card metadata, trimming the end, and replacing exactly the three header
words with single-word fillers. `gc-scavenge-chunk`
verifies the inner walk of a destination chunk. The queue can grow at
each call to the object's root enumerator. For an arbitrary object
address initially pending or newly enqueued, the walk visits it exactly once before
publishing the final sentinel as the next scan position. Progress follows
from positive object sizes within the chunk limit. The allocator derives a finite,
duplicate-free list of aligned addresses from its window and splits that list
at each successful reservation. Given coverage of the current chunk, the scan
removes visited addresses without relying on the callback for membership.
For every address in a duplicate-free input pool, membership in the returned
pool is equivalent to having remained unvisited. Object layouts and the
enumerator's preservation of the pending suffix supply contracts.

`gc-collection-phases` checks the production full-collection entry on both
word sizes. Strong roots, callback finalizers and VM finalizers feed three
marking waves before the collector computes destinations. Sweeping publishes
the survivor size and clears young marks. Compaction uses old-space marks
to select live young objects, updates ordinary and finalizer roots before
clearing marks, and restores chunk ends. The harness checks the selected
mode, callback identities, ordering and byte accounting. Enumeration,
object movement, finalizer behavior and bitmap operations supply contracts
at these call sites.

`tests/gc-mark-overflow-test.toit` exercises the untrusted
runtime with a cyclic graph of 320 live children, checking their payloads
and links after allocation pressure. A host run instrumented at the card
walker confirmed that overflow recovery ran for this test's snapshot UUID.

`gc-object-size` checks the production size dispatcher for all twelve tags
with valid class metadata and representable layout fields on both word
sizes. It also checks the overflow walker's one-word exception. For a
discovered object whose native size is one word, the mark covers the
whole extent and the native root enumerator delivers no reference slots,
even with weak-map skipping disabled. For a larger object, the grey test
reads the second mark inside the object, including across a card boundary.
The size coverage includes single-word fillers, free regions, promoted tracks,
internal and external byte arrays and strings, boxed numbers, and stacks.
The harness materializes the header and class entry and checks that the
reported extent matches the represented layout. Actual allocation of that
extent, construction of a complete partition, discovery of all roots and
preservation of the reachable graph across marking, movement and sweeping
remain separate obligations.

The Frama-C target `gc-page-scan-wp` checks the card traversal and filler helpers used directly by
`OldSpace::sweep` on both word sizes. The empty-card scan clears the
object-start entries of the empty run, stops at the first nonempty card or
the chunk end, and permits whole-chunk release only for an entirely empty
mark map scanned from its start. For every 32-bit card pattern and every
starting word from zero through 32, the filler loop writes its marker to
each unmarked word in the selected suffix and preserves the prefix and
every marked word. The caller supplies aligned card storage and the mark
map.

`gc-sweep-free-region` checks the production calculation of the interval
passed to free-list insertion. For an aligned run of one or more empty
cards it admits arbitrary nonzero neighboring mark words or a chunk
boundary. The preceding suffix and following prefix end exactly at the
nearest marks. At the chunk end the extent excludes the sentinel. Each
interval has room for the native header, and skipping filler writes in a
following card implies that every word after the prefix is marked. This
check takes the empty run and neighboring marks from the production card step.
Frama-C checks that the step reads the exact adjacent mark words, substitutes
the boundary values only at the chunk edges for an empty run, and advances
past the following marked card. An induction from card zero proves that
repeated steps terminate and select each nonempty card exactly once for any
valid number of cards. Intervening heap and free-list writes must preserve
the mark map.
The header constructor and insertion have separate proofs (`free-list-region`
and `free-list-search`).

For whole-object marking, `gc-mark-all` checks the native fast path and
selection of the slow path with both aligned and unaligned access on both
word widths. `gc-mark-range` checks the production slow marker, including
machine-width object sizes, against an arbitrary bit inside or outside the
requested interval. Its bulk-fill observer uses the contract of the native
32-bit word loop. `gc-bitmap-fill` proves that loop by induction over its
element count. These checks require a valid object extent and writable,
mark-table storage aligned for a 32-bit word. The harness varies the offset
of the table relative to the heap page's mark bytes. The C++ build of the fast path
with unaligned access uses little-endian words.

### The contract sweep (`contract-sweep.sh`, 2026-12-23)

An assumed contract that contradicts itself, or what its callers hold,
makes everything after the call provable. `contract-sweep.sh` looks for
such contracts among the functions and lemmas a unit only declares (some are
proved in another unit; they are probed all the same). It asserts `false`

* before and after a call made from the contract's own requires clause
  (`bare`);
* after every call in the rendered callers, in the state they really have
  there (`sites`; where the contract tells `result == 0` apart, for each
  case alone as well);
* after a call made while holding what a receive path holds, a heap with an
  external string or byte array over a lent block, with the ghost steps that
  bring two owners of the same bytes or header together (`held`). A plain
  `false` does not see such a contradiction: the chunks must be opened first.

The contract `HeapObject::clear_has_active_finalizer` had until 2026-12-23
("A failed decode leaves the heap", below) is found by `held`, and by `held`
only (tried on commit d6bcc978d of branch core/alloc-union). The self-test
(`--self-test`, section `contract-sweep-self-test` of `verified/check.sh`)
plants it, and a contradictory postcondition for the other two kinds. Run
the sweep when an assumed contract is new or changed.

What may be accepted is meant: `fail` (`ensures false`: it does not
return), and functions with `requires false`, whose calls are dead code
that the proofs show unreachable (for example `ByteArray::neuter` and
`HeapObject::clear_has_active_finalizer` in sender/external_send: the loop
of `take_buffer` over the transferred arrays, which an external handler's
encoder, without a process, never has); anything else needs a line in
`contract-sweep.txt`.

The sweep is a search, not a proof of consistency. It does not see a
contradiction that needs other ghost steps, that only one path of a caller
has, or that only one argument value has. `held` knows one kind of state:
contracts of pages, finalizer nodes and the mailbox meet `bare` and `sites`
only.

### The externals' ownership (wave 5, done)

A message (`msg_whole(m)`) owns its malloced buffer and its out-of-line
blocks `ps` (since branch ipc/prove-assumptions: the blocks of its table,
`msg_head`; before, the order of the pointers in the encoding, with the
abstract fact `encoded(b, cap, ps)` that the encoder wrote it). The decoder's predicate `dec`
holds, for IPC, the blocks after the j it has taken (`blocks_read_`), and for
a decoder with a process the `lent` tokens of the first k (one per entry
of the externals table: `lends_block(o, p, l, str)`, from allocate_external_*), and
block k when its allocation failed (status ALLOCATION_FAILED).
read_block hands block j to its caller (entry j of the table, checked
against its length; ownership is never created, only moved), MessageDecoder::deallocate
frees each block of the table once, and a decoder for a
process holds it out (`dec_out`) until register_external records the
token or mark_allocation_failed takes it back (`dec_af`).
remove_disposing_finalizers disowns every lent object (length 0, address 0:
`disown_external_memory`, model/disown.render) and clears its finalizer bit,
takes the objects the decode made out of the heap and turns every token
and its object's bytes back into the block (`block_given_back`), and gives
the whole message back (`dec_back`) with the heap of before the decode
("A failed decode leaves the heap", below); on a success every block was taken (decode checks it),
hence lent, and the tokens go to the GC (`gc_owns`). The "reads stop at the
first failure" fact is the condition `not_failed` on the decoder's reads
and marks (a decoder for a process takes no block after an allocation
failure). The finalizer bit is in the header word, so the receive
primitives keep `grows_class` (classes, lengths and aux words), not
`grows`. The malformed path of the three primitives fails the proof
without the drop (mutants *-malformed-delivered); the drop is applied
(05159afd). Modelling clear_has_active_finalizer's contract ("gives the
block back") exposed the double free of "Findings".

**A failed decode leaves the heap (2026-12-23, branch core/alloc-union;
on this line since integrate/round-5-decoder).**
Until then the contract of `HeapObject::clear_has_active_finalizer` was
assumed, and gave the block back while the object stayed in the model's
heap with its content's bytes. Once the allocators' contracts said that the
object's base is exactly `memory`, the two together were a contradiction:
VeriFast accepted `false` after the call, so what it "proved" of the receive
path after it was void (found by the review of the branch). Now the setter
is rendered and proved (it writes the header only), and
remove_disposing_finalizers ends with `heap(old, H)`: the objects the
decode made have left the heap, as garbage nobody owns, and their bytes are
the blocks again. (Since 2026-12-24, branch core/shared-bytes, the C++ also
empties those objects: the collectors and the verified core's heap model see
every object of the young pages, reachable or not, and a retry made a second
object over each block. `lent_back` asks for the words of a disowned object;
mutants receive-dead-array-owns and receive-dead-string-owns; the two
setters are rendered and proved in model/disown.render, mutants disown-*.)
What makes the
removal sound is part of the proof:
* no object of before the decode refers to one of the new ones: the old
  objects refer to old ones only (`heap_closed`, taken before the decode),
  and the decode writes none of them (`grows` keeps their words;
  `closed_same`). An array or map the decode had partly filled is a new
  object itself and leaves with the others;
* the C++ keeps no reference: the primitives return an error or null after
  it, and the contract has nothing left to state one with (an object not in
  `old` is not `good`);
* a second run of the primitive, after a collection, starts from
  `heap(old, H)` and the whole message.
On the GC's side one fact stays assumed (GC-class): an object whose
finalizer bit is clear frees nothing when it dies (VmFinalizerNode,
src/heap_roots.cc; the bounded jobs `gc-external-finalizer*`).
On this line the two allocators' contracts (`decoder/external_blocks.h`)
are assumed, not proved: what the proof above takes from them, that the
new object is external over exactly `memory` (`is_external`, `blob_base`,
a byte array's `blob_ok`) and that `lends_block` keeps the C library's
block and its bytes past the content, is by reading of src/heap.cc and
src/objects.h. (Branch core/alloc-union proved those contracts from
renderings of the bodies over raw memory, `heap/alloc_model.render` and
`heap/alloc_external.render`, which rest on the raw allocation's contract
proved by renderings of the allocators of src/sandbox_gc.cc and
src/third_party/dartino/two_space_heap.cc; those allocators were rewritten
on 2026-12-26, and none of that is on this line.) `block_given_back` is
proved in `decoder/given_back.c` against `lends_block`'s definition, which
only that file has (by review); `decoder/external_blocks.h` declares the
predicate abstract and the lemma's contract, which VeriFast checks the
proof against (its prototype check), so a proof that includes only the
header can neither open the predicate nor have VeriFast open it (negative
tests `lent-block-opened` and `lent-block-auto-opened`,
`decoder/negative_open_lent.c`; both verified while the definition was in
the header).
Negative tests: `block-given-back-*` (`decoder/given_back.c`: the object put
back into the heap after it, which is the contradiction; its bytes used
twice; the bit not cleared; `false`), `receive-finalizer-kept` (the setter's
call taken out) and `receive-failure-live` (`false` at the end of the
failure path is refused).

### The retry obligation (wave 7)

The core's contract for a call of a C++ primitive (gc_call_primitive)
takes the whole C++ call as ONE step, including the calls after a GC when
the primitive failed for want of memory (MALLOC_FAILED, ALLOCATION_FAILED,
CROSS_PROCESS_GC; v2_primitive_failed, at most four calls). That is a
completion of the original step only if a failed call has no visible
effect: no existing object written, no message sent or consumed, no
resource, timer, notifier or finalizer registered, no malloced memory kept
or freed. New objects that nothing references are garbage (the GC before
the retry removes them), and so is a VM finalizer node whose object gave
its memory back (a failed decode). The ffi proof states this as the
assumption `prim_retry`; this wave discharges it per primitive.

Reach: every C++ primitive of the untrusted policy, 150. The 35 core, 2
bitmap and 7 timer and events primitives that stay C++ are called
directly; the 106 core primitives ported to Rust call their C++ primitive
when the port declines (NeedsGc: an allocation did not fit; NotPorted:
proxies, copy-on-write byte arrays not yet copied, sums above
MAX_BLOB_LENGTH, ...). The Rust side cannot decline after an effect: Verus
proves `NeedsGc`/`NotPorted` leave the heap equal (`prims::prim_post`) and
the machine unchanged (`rarrays::rust_primitive_r`, `res is None ==>
*final(m) == *old(m)`).

Classification (CONTRACTS.toml `[prim_retry]`, checked by
contract_check.toit: the untrusted set is read from src/primitive_policy.cc
and src/primitive.h; a primitive missing, classified twice or not in the
set fails the gate, so a new primitive in the untrusted set must be
classified):

| Class | Count | Evidence |
|---|---|---|
| (a) cannot fail for want of memory | 62 | proved never to return an out-of-memory error (branch proofs/never-oom, below): 15 by VeriFast (`not_oom` in the contract), 5 by ESBMC jobs of the body (`CXXV_NOT_OOM`), 42 unreachable (C++ behind ports that never fall back); contract_check.toit takes the class from these and still checks the body for allocating calls, argument kinds and out-of-memory errors as a cross-check (until branch proofs/never-oom the only evidence) |
| (b) fails for want of memory only before any visible effect | 88 | 86 by tests/ctest/prim-retry-test.cc (below), 82 of them also proved with VeriFast (`oom_clean` or `oom_unchanged`, below; 79 before branch proofs/receive-retry, 77 before branch proofs/primitive-leftovers, 63 before wave 12, 37 before wave 10, 30 before wave 9, 25 before wave 8), 4 of them proved by ESBMC jobs of the body (evidence "esbmc", below: process_send, timer.init, timer.create, events.register_monitor_notifier; branch proofs/retry-rules), none tested only (the receive primitives proved since branch proofs/receive-retry; 3 before it, 7 before branch proofs/retry-rules, 9 before branch proofs/primitive-leftovers, 23 before wave 12, 49 before wave 10, 56 before wave 9); task_new and encode_error (not in the ctest: a format-1 path needs an interpreter, encode_error a scheduler thread) proved by ESBMC jobs of the body since branch proofs/retry-rules (reviewed before) |
| (c) violates it | 0 | |

tests/ctest/prim-retry-test.cc makes every allocation of a call fail in
turn, the k-th and all after it, for every k up to the number a successful
call makes (the linker wraps malloc, calloc, realloc, free and
TwoSpaceHeap::allocate, through which every heap object but instances is
allocated; libstdc++ is static, so `new` is wrapped too). For each failure
reported as out-of-memory it compares the arguments (deeply: fields,
elements, bytes, finalizer bits, string hash codes), the process
(mailbox, main and spawn arguments, timers, resource groups, object
notifiers, external memory, finalizers to run) and the malloc balance with
the state before the call, then the retry with a call that never failed.
task_has_messages fails for want of memory by the process's limit, not an
allocation: the test sets the limit. 86 primitives, host and host32; a
mutant that drops timer.create's `remove_timer()` on a failed malloc fails
it (the timer quota counter leaks). Limits: instance allocation
(ObjectHeap::allocate_instance, inline allocate_new_space) is not wrapped
(the receive path's maps; their allocation failure is in the wave-5
VeriFast proof); the process is format 1, so task_new's format-2 path and
encode_error are reviewed.

Proved with VeriFast (evidence "verifast", LP64 and ILP32) for 25 of the
rendered primitives: array_new, byte_array_convert_to_string,
string_to_utf_16, utf_16_to_string, crc, float_to_string, float_parse,
float_round, the four integer formatters, smi_divide, smi_mod,
large_integer_divide, large_integer_mod, int_parse,
seconds_since_epoch_local, platform, architecture, time_info, time,
get_real_time_clock, add_finalizer and task_has_messages. Their contracts
state `oom_clean(objs, H, objs2, H2, result)` (model/objects.render): an
error result (a marked word; every out-of-memory error is one) leaves
every object of the heap before the call unchanged. It is stated for every
error, not only the out-of-memory ones, so it needs no identity of the
error roots, and it holds for these primitives because each of their
errors comes before any write to an existing object (most contracts
already said so per error; get_real_time_clock needed the chain of
`same_obj` through its second integer, `same_obj_trans`). The argument
slots and the rest of what each contract owns (add_finalizer: the
registered callbacks, unchanged on every error by `addition_out`) are in
the contract. contract_check.toit checks that the definition's contract
states `oom_clean` and that run.sh proves the rendering. Mutant
finalizer-primitives-oom-after-effect: add_finalizer returning
MALLOC_FAILED after the registration fails at `oom_clean`.

Wave 8 adds five: string_write_to_byte_array, byte_zap and blit
(`oom_unchanged`, below) and read_uint_big_endian, read_uint_little_endian
(`oom_clean`; their C++ runs when the Rust port declines,
`prims/read_bytes.render`).

Wave 9 adds seven, all C++ behind Rust ports: read_int_big_endian and
read_int_little_endian (`oom_clean`, `prims/read_bytes.render`), and the
writers byte_array_replace, put_uint_big_endian, put_uint_little_endian
(`prims/put_bytes.render`), put_float_32_little_endian and
put_float_64_little_endian (`prims/put_float.render`), which decode a
MutableBlob first and so state `oom_unchanged`. Their success result is
the null object, a heap object: `oom_unchanged` now has the disjunct
`mem(result, objs2)` that `oom_clean` already had (model/retry.h; the
lemma `heap_object_not_oom` proves from the heap that such a result is
not an `oom_error`). Mutant byte-array-replace-oom-after-copy (an
out-of-memory error after the copy-on-write copy).

Wave 10 adds the allocating primitives behind the Rust ports, whose C++
runs when the port's allocation does not fit (NeedsGc): byte_array_new
(`prims/allocating.render`) and array_expand (`prims/array_expand.render`),
both `oom_clean` (the allocation is their only failure for want of memory,
before anything is written). Mutants byte-array-new-memset,
array-expand-old-length, array-expand-copy-long (memory safety). Also
string_add, concat_strings and string_slice (`prims/strings.render`,
`oom_clean`; mutants concat-strings-bound, string-add-bound,
concat-strings-failed-part, string-slice-copy-long). concat_strings
decodes each part twice, before the allocation (to sum the lengths) and
after it (to copy): the proof shows the second decoding gets the same
lengths (`decoded_stable`: what byte_content decodes depends only on the
objects it reaches, which the allocation keeps; the Blob decoder's
contract now states its result's length as `decoded_length`), and copies
with the new string taken out of the heap (`foreach_restrict`: the old
objects reference only each other), so a part is never the new string.
Also the eleven float primitives that box a double (`prims/float_ops.render`:
float_unary_minus, float_add, float_subtract, float_multiply,
float_divide, float_mod, float_sqrt, float_ceil, float_floor, float_trunc,
number_to_float) and ten integer primitives whose result may be a large
integer (`prims/int_ops.render`: large_integer_add, _subtract, _multiply,
_unary_minus, _not, _shift_left, _unsigned_shift_right, smi_unary_minus,
smi_shift_left, smi_unsigned_shift_right), all `oom_clean`; mutants
float-add-returns-receiver, smi-shift-left-count,
large-integer-unsigned-shift-count. Still tested only (23): the bitwise
and/or/xor primitives (VeriFast needs a range lemma between a call's
result and the operator, and bitops.gh's `bitxor_signed_limits` states
`|`, not `^`), large_integer_shift_right (an arithmetic shift by a
run-time count: no rendering rule yet), smi_add, smi_subtract,
smi_multiply (`goto`, `__builtin_mul_overflow`: no rendering rules),
the four raw float conversions and number_to_integer (bit_cast and the
double-to-int64 conversion), string_from_rune (array initializers), and
the message, timer and notifier primitives (below).

Wave 12 adds fourteen, all C++ behind Rust ports and all `oom_clean`:
smi_and, smi_or, smi_xor, large_integer_and, large_integer_or,
large_integer_xor, smi_add, smi_subtract and large_integer_shift_right
(`prims/int_bits.render`: the signed range of `^` proved from VeriFast's
Z definitions; smi_add's `goto overflow` by the translator's goto and
label rules; the arithmetic shift by a run-time count by its asr_int64
rule), float_to_raw, float_to_raw32, raw_to_float and raw32_to_float
(`prims/float_raw.render`) and string_from_rune
(`prims/string_from_rune.render`: the translator's array-initializer
rule). Mutants int-bits-shift-count,
int-bits-xor-smi, float-raw32-range, float-raw-returns-argument,
string-from-rune-length. Still
tested only (9), with what blocks each: smi_multiply
(`__builtin_mul_overflow` has no rule, and its success path returns the
product as a tagged word: the parity of a product through the modular
conversions to a word and back to an address, `truncate_signed` and
`truncate_unsigned`, for which VeriFast's library has no lemma),
number_to_integer (VeriFast 26.10 has no double-to-integer conversion,
no `vf__int128_t_of_double`, and its double comparisons are
uninterpreted, so the C++'s range check cannot be connected to the
conversion), the
receive primitives (below; the decoder's contracts), and the message,
timer and notifier primitives (scheduler contracts: process_send,
timer.init, timer.create, events.register_monitor_notifier; the ESBMC
body checks of the README's primitive table cover their failure
paths, not as `oom_clean`).

string_write_to_byte_array, byte_zap and blit install a copy-on-write byte
array's copy (a write to an existing instance) before a later argument or
range check can fail with another error, so `oom_clean` does not hold.
They state `oom_unchanged(prog, objs, H, objs2, H2, result)`
(model/objects.render): a result the retry protocol retries,
`oom_error` (moved from ffi/interpreter_v2.render to the model, the same
definition: a marked error that decodes to MALLOC_FAILED's,
ALLOCATION_FAILED's or CROSS_PROCESS_GC's root by address), leaves every
object of the heap before the call unchanged. Proving that the other
errors are not out-of-memory ones needs the error roots to be distinct:
FAIL(OUT_OF_BOUNDS) decodes to the OUT_OF_BOUNDS root, Error::from of a
root decodes to that root only if the root is a heap reference above the
immediate errors. Decision (wave 8): a model fact checked where the
program is loaded, not an assumption. The `process` predicate's body
(objects.gen.c; `process_program` hands it out) states
`error_roots_ok(drop(Program_FIRST_ERROR_INDEX, program_roots(prog)))`
(the error roots are heap references at or above `Error::MAX_TAGGED_ERROR`
at pairwise different addresses), ProcessGroup::create refuses a program
for which `Program::has_valid_error_roots` (src/program.cc) is false, and
VeriFast proves that this function returns exactly `error_roots_ok` of the
root table (`loader/error_roots.render`, LP64 and ILP32; mutants
error-roots-skip-neighbour, error-roots-heap-check). The definitions and lemmas
are in model/retry.h, included only by the renderings that use them: in
objects.gen.h, which every rendering includes, they made the unrelated
utf16-to-8 proof fail (Z3's search depends on the declarations in
scope; it failed on ILP32 with the lemmas there, and on LP64 with the
fixpoints in the `program` predicate). Regression test
tests/ctest/program-error-roots-test.cc: a compiled program passes, each of
the 378 pairs of equal error roots, a smi, a low address and a word tagged as a marked error is
refused by the check, and ProcessGroup::create refuses the samples. The
lemmas `immediate_error_not_oom` and `marked_root_not_oom` give the facts a
proof needs; the named accessors (`Program_wrong_object_type`,
`Program_permission_denied`) now state their slots (checked against the
native accessors by the ESBMC error-roots harness), Error::from the marked
word's quotient. Object::mutable_byte_content states the same retry fact:
an out-of-memory error comes only from a call that changed nothing on a
non-byte-array (its copy-on-write allocation), so the slice case that
fails after an inner copy reports WRONG_OBJECT_TYPE. Mutants (an
out-of-memory error after the copy): mutable-byte-content-oom-after-copy,
string-write-oom-after-copy, byte-zap-oom-after-copy, blit-oom-after-copy.

The receive primitives (decision, wave 8): their contracts now state that a
result `oom_error` retries leaves the mailbox (the same first message,
queued and whole again) or the arguments slot (`a2 == a`) unchanged, and
every other result is an object or another error (proved; mutants
receive-oom-drops-message, arguments-oom-drops-slot, and since branch
proofs/receive-retry spawn-arguments-oom-drops-slot).

The heap part (branch proofs/receive-retry; designed in branch
proofs/retry-rules): the three contracts state `oom_clean(objs, H, objs2,
H2, result)` besides `grows_class` (kept), proved on LP64 and ILP32, and
their evidence is "verifast". What "state unchanged" means for a receive
that fails for want of memory (FAIL(ALLOCATION_FAILED): the result
array, or an allocation of the decoder, failed), each part proved:

* The message is still there for the retry: task_receive_message's
  mailbox has the same first message (`m2 == m`), queued, which owns the
  whole message again (`queued`: `msg_whole`, the malloced buffer with
  its header and table and every out-of-line block of the table);
  main_arguments' and spawn_arguments' slot holds the same message
  (`a2 == a`), whole.
* The externals the message carries are neither freed nor adopted: each
  block the decode took was lent to the external string or byte array
  allocated over it (`lends_block`: its VM finalizer would free it);
  remove_disposing_finalizers empties that object, clears its finalizer bit and takes
  the object out of the heap, which
  gives the block back to the message; the block whose allocation failed
  is the decoder's again, the blocks after it were never taken. The
  external-memory accounting (register_external_allocations) happens only
  after a successful decode (it needs `dec_done`). That an object whose
  bit is clear frees nothing is the GC's side (assumption `gc_owns`'s
  counterpart, trusted as before).
* Every object of the heap before the call is unchanged: its whole
  `oinfo` (header with the finalizer bit, length, fields or elements, aux
  words, number); the objects allocated before the failure (the result
  array, decoded strings, arrays, maps, numbers, the external objects
  over the given-back blocks) are referenced by no old object and not by
  the result (an error): unreachable garbage, which the collection
  before the retry removes (an external object's VM finalizer node is
  deleted without freeing its block, the bit being clear).

How: every decode function of `decoder/message_decoder.render` (decode,
TisonDecoder::decode, decode_any, decode_array, decode_map,
decode_string, decode_byte_array, decode_double, decode_large_integer,
decode_integer) ensures, besides `grows(objs, H, objs2, H2)`,
`forall(objs, (same_obj)(H, H2))`: it writes only the objects it
allocates (`same_alloc` after each allocation, `same_write` after each
field or element write of its own new object, `same_obj_trans` after a
nested decode). The decoder predicate `dec` (and `dec_out`, `dec_af`,
`dec_pend`) has two ghost lists, `old` (the caller's objects: the receive
primitives give the heap before the decode, `dec_rebase`) and `cur` (a
subset of the current heap), and states `ext_new` of every entry of the
externals table: an object not in `old`, in `cur`. register_external
needs its object outside `old` (it was just allocated: the decode
functions require `subset(old, objs)`) and adds it to `cur`; the decode
functions keep `subset(cur, objs2)`. remove_disposing_finalizers then
takes each entry's header out of the heap (it is one of the heap's
objects) and clears its bit:
HeapObject::clear_has_active_finalizer is now stated over the object's
header (`header(self, hw)` to `header(self, hw + (active_flag(hw) ? -32 :
0))`, the contract prims/finalizers.render proves against the body; since
branch core/alloc-union (on this line since integration round 5) proved here too, and without the block) instead of over the whole heap (where it
allowed any class-keeping change of every object); remove_disposing_finalizers
ensures `forall(old, (same_obj)(H, H2))` besides `kept_class` of every
object (`finish_flag_clear`, `kept_class_clear`, the bit lemmas of
prims/finalizers.render). The primitives compose the two with
`same_trans`. Mutant decoder-writes-decoded: decode_array writing into the
decoded element (for all the decoder knows an object of the heap before
the call) instead of its new array fails at `same_write`.

The limits are the model's, as for the other `oom_clean` proofs: the
bytes of strings and byte arrays are not in `oinfo` (the decoder copies
bytes only into the byte array it allocated, through that object's
`blob_take`), and the GC's remembered set (at_put's write barrier) and
the heap's last allocation result are GC state; the allocator's
contract-only functions are trusted as elsewhere.

### The retry obligation by model-checker jobs (branch proofs/retry-rules)

Six primitives whose bodies VeriFast does not render (scheduler, timer,
event-source and interpreter calls) had ESBMC jobs of their bodies that
checked the failure paths' results and call sequences, not the retry rule
as such. Their harnesses now state it (`harness/oom_clean.h`): on an
out-of-memory result (`cxxv::is_oom_result`: FAIL(MALLOC_FAILED),
FAIL(ALLOCATION_FAILED), FAIL(CROSS_PROCESS_GC)) the properties
`CXXV_OOM_CLEAN` (messages starting "oom_clean: ") check that the caller
process and every object the primitive reaches are word for word as a
snapshot taken before the call (`cxxv::Snapshot`, unrolled at compile
time, no loop), and that nothing was registered, published, sent or kept.
Evidence "esbmc" in CONTRACTS.toml names the harness, the jobs and a
mutant; contract_check.toit checks that the harness calls the primitive
and states an oom_clean property, that run.sh runs each job at LP64 and
ILP32 (directly or through a function it spawns at both widths) and not
as a known no-verdict job, and that the mutant (a `cpp_violation`)
expects an oom_clean property.

| Primitive | Job | Statement on an out-of-memory result | Stubbed callees (their backing) | Mutant (violates) |
|---|---|---|---|---|
| process_send | process-send-body | no message published (the encoder's take_buffer, which neuters the transferred byte arrays, not called) or delivered; the message buffer released by the encoder's own destructor (in the class: run.sh `process_send_model`, CXX-VERIFICATION-PILOT.md T4); the sender process and its group unchanged; the argument slots | encode_any (VeriFast: MessageEncoder_encode keeps `[f]heap(objs, H)`), the scheduler's send_message_from and boot_process_id (not reached / read only) | process-send-oom-publishes: take_buffer before the MALLOC_FAILED of the SystemMessage allocation |
| timer.init | timer-init | no group registered; the caller process and the timer source unchanged | the proxy allocation (the allocator's contract), may_add_permanent_resource_group (read only, by review) | timer-init-oom-gives-back: a remove_timer() on the failed group allocation (a slot it never took) |
| timer.create | timer-create | no timer registered; the caller process (its timer count: the slot taken before the timer's allocation given back), the group and the argument proxy unchanged; the argument slot | the proxy allocation (allocator), register_resource (not reached) | timer-create-oom-keeps-slot: the remove_timer() dropped |
| events.register_monitor_notifier | monitor-notifier-oom (new, harness/monitor_notifier_oom.cc) | with the real update_resource_monitor and ObjectNotifier constructor and destructor, either allocation failing: the resource has no notifier (its state and group kept); the caller's notifier list (its anchor) and mailbox, a notifier it already had, the group's fields, the event source's mutex and the argument proxies unchanged (the registration reaches the process only through the list and the mailbox); nothing sent; no leak (`--memory-leak-check`) | the mutex (Locker), send_notify_message (not reached) | monitor-notifier-oom-keeps: the `delete notifier` of the failed message allocation dropped |
| task_new | task-new | the caller process (its task, the core's epoch), the running task and the code unchanged; no interpreter call; the argument slot | allocate_task (the allocator's contract; allocate-task, task-retry-fields) | task-new-oom-installs: the (null) task installed before the ALLOCATION_FAILED return |
| encode_error | encode-error-body | the caller process, the current task and its stack unchanged; the native buffer released; the argument slots | the trace encoder (writes no heap object and no program data: the jobs encode-trace-*, below), store_stack/load_stack (nothing for format 2, the untrusted programs' format), allocate_byte_array (allocator) | encode-error-oom-switches: a task switch (the epoch advanced) before the ALLOCATION_FAILED return |

The statement is the out-of-memory case only (VeriFast's `oom_clean` is
stated for every error): process_send hands the message over before its
last errors (PERMISSION_DENIED, QUOTA_EXCEEDED after delivery), which are
not retried. The snapshots cover defined objects: ESBMC 8.6 reads the words
of a placement-constructed Process, of an extern Process written and
restored, and of an `extern SchedulerThread` inconsistently, and a snapshot
of an extern object of arbitrary contents costs it gigabytes
(CXX-VERIFICATION-PILOT.md T5). So the callers of timer-init, timer-create,
task-new and encode-error-body are Process objects of static storage (the
fields the harness does not set are zero; the primitives read only those
it sets), monitor-notifier-oom compares the sub-objects of its extern
Process the registration can reach (the notifier list's anchor, the
mailbox), and no job snapshots the scheduler thread (task_new and
encode_error reach it only through the interpreter stubs, which change
nothing: task-new checks that none is called).

encode_error's stubbed trace encoder (branch proofs/receive-retry; until
then read-only on the heap by review): the jobs encode-trace-* (harness
`../harness/encode_trace_readonly.cc`, LP64 and ILP32, CONTRACTS.toml
`callees` of the encode_error entry, which contract_check.toit checks
like `jobs`) prove that ProgramOrientedEncoder's constructor and
`encode_error(Object*, Object*, Stack*)`, with everything the trace calls
(Visitor::accept, EncodeVisitor's visit_* methods with visit_elements,
skip_collection and is_valid_list, Stack::frames_do, v2_frames_do and
V2FrameWalker, EncodeFrameCallback, the Encoder writers and
MallocedBuffer::put_byte), write no heap object and no program data
(roots, class ids, tables, bytecodes, snapshot UUID): properties
"trace_readonly: ...", a snapshot of every harness object (the program
field by field) compared after the call, with ESBMC's pointer checks.
The argument is modular, one job per function on objects of arbitrary
contents: the recursion goes through accept (and visit_task's call of
visit_instance), which is a stub that writes no heap memory in every job
but encode-trace-accept, and encode-trace-accept proves accept's dispatch
given the visit_* methods; a trace is a finite call tree (nesting limit
16, bounded loops), so by induction on its height none of its calls
writes the heap. Jobs: accept (any header), scalar (smi, double, large
integer, the oddball roots), string (internal up to the 256 bytes the
255-byte cut reads, external of any length), byte-array (internal up to
the 40 bytes encoded, external raw of any length, proxy), array (every
level, any length), instance (a list whose fields are any references of
the heap, any other instance), task, stack (format 2, at most 3 frame
records, any skip count and bytecodes), frame-step (one iteration of the
frame walk at any cursor of a stack of any size: the walk for any number
of frames), format1 (format-1 frames_do, reachable from trusted
processes only: src/primitive_programs_registry.cc refuses a format-1
program for an untrusted policy; 3 slots), error-body (the constructor
and encode_error's body). Every job-width is in the fast tier (2 to 70 s
CPU) except encode-trace-instance/LP64 (about 290 s) and
encode-trace-format1/LP64 (350 s), in the slow tier; encode-trace-stack/LP64
has a 7 GB `fast_cap`. Mutant encode-trace-writes-instance:
visit_instance stores the class id into the instance it encodes. Two
ESBMC defects met (CXX-VERIFICATION-PILOT.md T6, T7: virtual calls on a
local EncodeVisitor, pointers in raw word storage) are worked around in
the harness, each a false alarm or a cost, not a weaker property.

### The retry obligation's class (a) (branch proofs/never-oom)

The 62 primitives of class (a) never fail for want of memory, so the
retry protocol (v2_primitive_failed: a result whose unmarked error is the
MALLOC_FAILED, ALLOCATION_FAILED or CROSS_PROCESS_GC root) never collects
and calls them again. Until this branch that was a textual check of their
bodies (contract_check.toit: no allocating call, argument kind or
out-of-memory error in the text), which an allocation behind a helper, a
macro or a callee escapes. It is now a proved postcondition, or the
primitive's C++ is unreachable:

    fixpoint bool not_oom(void *result) {
      return is_smi_w((uword)result) || is_heap_w((uword)result) || (uword)result % 4 != 3 ||
             (Program_FIRST_ERROR_INDEX <= (uword)result / 4 && (uword)result / 4 < Program_ROOT_COUNT &&
              (uword)result / 4 != Program_ALLOCATION_FAILED_INDEX && (uword)result / 4 != Program_MALLOC_FAILED_INDEX &&
              (uword)result / 4 != Program_CROSS_PROCESS_GC_INDEX);
    }
    fixpoint bool not_oom_in(list<void *> objs, void *result) {
      return mem(result, objs) || not_oom(result);
    }

(model/objects.render): no marked word, or an immediate error (FAIL)
naming an error root other than the three. It is stated without the
program, as `oom_clean` is; model/retry.h proves the link to the retry
protocol's own predicate, `not_oom_no_retry` (`[_]program(prog, _)`,
`error_roots_ok` of its roots, `not_oom(raw)` give `oom_error(prog, raw)
== false`: the error's root is at another address than the three, by the
loader's check of distinct error roots, wave 8) and `not_oom_in_no_retry`
(the same from the heap, `heap_object_not_oom`). `not_oom_in` is for a
result that may be an object of the heap after the call (the null object,
a boolean), whose tag VeriFast knows only through the heap.

| Evidence | Count | Primitives |
|---|---|---|
| VeriFast (`not_oom(result) == true` or `not_oom_in(objs, result) == true` in the ensures, first among the pure facts; LP64 and ILP32) | 15 | word_size, gc_count, process_current_id, process_system_id, random, spawn_method (prims/word_size, gc_count, process_ids, random, spawn_method.render: smi results); blob_hash_code, hash_simple_json_string (blob_hash.render), string_length, json_skip_whitespace (blob_helpers.render: a smi or FAIL); byte_array_is_valid_string_content (blob_validation.render), string_at (string_at.render), remove_finalizer (finalizers.render), byte_array_is_raw_bytes and byte_array_at_put (byte_array_access.render; their C++ is also unreachable): `not_oom_in` |
| ESBMC (`CXXV_NOT_OOM` right after each call of the primitive in its harness, cxx/harness/oom_clean.h; LP64 and ILP32) | 5 | timer.arm (timer-arm, timer-arm-deadline), timer.delete (timer-delete), events.read_state (event-read-state), events.unregister_monitor_notifier (event-notifiers), task_transfer (task-transfer) |
| Unreachable (the C++ behind a port of `prims::never_falls_back`, [unreachable]) | 42 | the comparisons, array and blob accessors and the others of the list, less the two above |
| Textual only | 0 | |

The harnesses' statement is the same as VeriFast's (`cxxv::not_oom_result`:
not marked, or an immediate error with an index other than the three),
with two qualifications. The timer and event harnesses give the process's
null object as an arbitrary word (an extern HeapObject*), which can be a
marked one; their statement is the implication "if the null object is a
heap reference, as the VM's is (the image verifier's `roots_ok`), the
result is not_oom" (`CXXV_NOT_OOM_OR_NULL`), not an assumption, so the
jobs' other properties keep the arbitrary word; a first version that
accepted the null object as itself let a mutant's MALLOC_FAILED word pass
as a null object of that value. task_transfer's transfer result is
`Primitive::mark_as_error` of the task it switches to
(`CXXV_NOT_OOM_OR_TASK`, `marked_task_result`: the task argument has the
TASK_TAG class and the result is its marked word; read through the
argument, since ESBMC cannot follow the pointer made from the marked
word). That one is a marked word that
the retry protocol unmarks and compares with the three roots; no task is
one of them because the error roots are strings (spec v2/image.rs
`roots_ok`, `string_root` for every root from ROOT_FIRST_STRING_I on,
checked by the proven image reader at install). The textual check did not
see this case (its tokens are allocations).

Mutants: one per rendering (run.sh `not-oom-*`, VeriFast: an out-of-memory
error on some path, its error word proved by `error_word` or written out,
fails the clause) and two controls (`not-oom-control-blob-hash`,
`not-oom-control-string-at`: the same change with OUT_OF_BOUNDS verifies);
one per ESBMC family (`not-oom-timer-delete`, `not-oom-events-read-state`,
`not-oom-task-transfer`: an error check failing with an out-of-memory
error violates the "not_oom: " property; the timer one with
`-DCXXV_HEAP_NULL`, which makes the harness's null object a heap
reference, so that the reported trace does not meet the implication
vacuously). contract_check.toit
(check-never-oom) derives the evidence per primitive from the proofs (the
clause in every rendered definition's ensures, a `pass` entry and a
mutant; the `a_esbmc` entries' harness, jobs and mutant; the
[unreachable] list), keeps the textual check of check-prim-retry as a
cross-check, lists a primitive with textual evidence only, fails on one
with none, and fails when the model's definitions, the two lemmas or the
harness statement change.

### The read-only clause (branches proofs/prims-read-only, proofs/ro-bytes)

The run-level theorem `theorem_process_program_heap` (docs
sandbox-guarantee.md clause 7) consumes one fact of the primitives'
heap contract: `prim_heap_ok`'s `h[i].ro ==> h2[i] == h[i]`, with
`h.len() <= h2.len()`. Until this branch the C++ primitives had it as an
assumption (11 showed it at their write sites, the others' `grows` does
not constrain fields). Now its C++ statement is a postcondition of every
rendered primitive, `model/objects.render`:

    fixpoint bool ro_same(Process *p, fixpoint(void *, oinfo) H, fixpoint(void *, oinfo) H2, void *o) {
      return !in_program_heap(p, o) || H2(o) == H(o);
    }
    fixpoint bool ro_kept(Process *p, list<void *> objs, fixpoint(void *, oinfo) H, fixpoint(void *, oinfo) H2) {
      return H2 == H || forall(objs, (same_obj)(H, H2)) || forall(objs, (ro_same)(p, H, H2));
    }

stated as `ro_kept(process, objs, H, H2) == true` right after the heap
chunk of the ensures (so that a violation is the first failure VeriFast
reports), for every result, success and every error. How it relates to
the Verus clause:

* Which objects are read-only: `in_program_heap(process, o)`, the range
  `[program_, program_ + program_heap_size_)` that
  `Process::on_program_heap` tests (rendered in the model; the image's
  size, `image_bytes`). The core's heap model makes the read-only
  objects exactly those in the program-heap range (verified/core
  TRUSTED.md, "Heap model integrity", `heap_model_ok`), which is how the
  Verus `ro` flag and this range are the same set. An object's identity
  is its address, so its `ro` flag cannot change; new objects come from
  the allocator, outside the program heap (its contract). `h.len() <=
  h2.len()` is `grows`' `subset(objs, objs2)`, which every primitive
  states already.
* What "unchanged" covers: `oinfo`, i.e. the header (class), the length,
  the words (an instance's fields, an array's elements), the auxiliary
  words (a blob's internal length, external address and tag) and a large
  integer's number. A double's payload is not modelled (its body is
  only its header in `body`); the double primitives only allocate.
* What `oinfo` does not hold: **the bytes** of a string or byte array
  (`byte_array_body` and `string_body` hold their contents as `uchars(..,
  _)`, outside `H`). They are kept by ownership instead (branch
  proofs/ro-bytes, next section): the heap predicate holds the body of a
  program-heap string or byte array only at half, so no proof can write
  them.

#### The bytes: program-heap blob bodies at half (branch proofs/ro-bytes)

`model/objects.render`:

    fixpoint uword ro_lo();  fixpoint uword ro_hi();
    fixpoint bool ro_obj(void *o) { return ro_lo() <= (uword)o && (uword)o < ro_hi(); }
    fixpoint real body_share(fixpoint(void *, oinfo) H, void *o) {
      return ro_obj(o) && blob_tag2(header_tag2(o_hw(H(o)))) ? (real)1/2 : (real)1;
    }
    heap_obj(objs, H)(o) = header(o, ..) &*& .. &*& [body_share(H, o)]body(o, ..) &*& ..

and the process predicate ties the range to its program heap,
`(uword)prog == ro_lo() &*& (uword)prog + n == ro_hi()` (`n` the
`program_heap_size_` the predicate already equates with
`image_bytes(prog)`), so `ro_obj(o) == in_program_heap(p, o)` (lemma
`ro_obj_process`). The open/close lemmas (`heap_open`, `string_open`,
`byte_array_open`, `blob_take`/`blob_give`, the slice lemmas of
`prims/read_slice.h` and `blob/borrow_slice.h`) hand the body out at the
share (`[f * body_share(H, o)]`). A write needs full permission
(VeriFast: "Assignment requires full permission", a callee's `uchars_`),
so a proof writes a blob's bytes only where it knows `ro_obj(b) ==
false`: a new object (the allocator's `in_program_heap(p, r) == false`,
then `ro_obj_process`: one ghost call at each of the 9 places that fill a
new blob), or a writer's destination (`mutable_byte_content`'s
program-heap check, recorded in `mutable_result` as `ro_obj(b) ==
false`; `byte_array_at_put`'s check). Nothing else changed: the 77
allocate-only primitives need no step, the 9 writers none beyond
`mutable_byte_content`. Readers that took a whole chunk take any fraction
now (`[?q]uchars`; the contracts of strtod and memmove's separate-chunk
mode take a fraction of the source, as VeriFast's own memcpy does).

What exactly is proved (the soundness argument). Take a C++ primitive
whose rendered body VeriFast verifies against a contract that holds the
heap (any fraction), at most one process predicate and no byte chunk of
its own (contract_check.toit checks this per primitive), called in a state
where the contract's precondition holds of the real memory with
`ro_lo`/`ro_hi` interpreted as that process's program-heap range (they are
uninterpreted, so the proof holds for every interpretation; the process
predicate fixes it). In that state every program-heap string or byte
array of `objs` has its body (its length and address words, its hash and
internal-length half-words, its content inside the object or at its
external address, a string's trailing NUL) owned fully by the caller, of
which the heap predicate hands the primitive half; the other half stays
with the caller as a frame. VeriFast is sound for fractional permissions:
a verified function preserves every frame on every path it returns on, so
after the call the caller's half still holds with the contents it held
before, and these bytes are unchanged, for every result. The contract-only
callees that receive the heap (the allocators: `Process_allocate_byte_array`,
`Process_allocate_string__word`, `ObjectHeap_allocate_array`/`instance`/
`double`/`large_integer`, the decoder's `allocate_external_string`/
`byte_array`) are trusted to satisfy their contracts in the same sense
(TRUSTED.md V2, "a new object ... nothing else changed"): they get only
half of a program-heap blob's body, so they too must not write it (they
allocate outside the program heap). Still trusted: the seam that the
C++ `in_program_heap` range is the spec's `ro` (`heap_model_ok`, the
`heap` bridge), VeriFast itself, and those allocator contracts. A
proof that held the process predicates of two processes of different
programs would admit no interpretation (vacuous, not unsound): every
primitive body holds one.

Mutants (run.sh, `ro-bytes-*`, CONTRACTS.toml `byte_mutants`, one per
rendering of the `ro-kept-*` mutants, 34, at the same place): the
primitive writes byte 0 of the process's null object if it is an internal
byte array, taking its content out of the heap as a writer does
(`heap_holes_open`, `blob_take`), and must fail with "Assignment requires
full permission". `ro-bytes-control`: the same write after the program-heap
check and `ro_obj_process` verifies (so the mutants fail only because the
object may be in the program heap). `ro-bytes-full-chunk`:
`byte_array_at_put` without its program-heap check cannot give
`Bytes::at_put` the full content chunk it requires.

Option A (the bytes in `oinfo`, compared by `ro_kept`) was prototyped on
the same families: it works, but needs a bytes output on `body`,
`byte_array_body`, `string_body` and `external_bytes` (every open and
close of a body in the model), about 60 lines of lemmas, 5-6 ghost lines
at every blob write and a new ensures for every helper that hands the
heap back after writing a blob (and its callers); option B needed about
25 model lines and one ghost call per new-blob write, at the same solver
cost (/home/flo/work/opentoit-sandbox-artifacts/ro-bytes/README.md).

Lemmas (proved, model/objects.gen.c): `ro_kept_forall`, `ro_kept_trans`
(composition over a grown heap) and `ro_kept_write` (one object written,
`H2 == fupdate(H1, o, H2(o))`, that is new or outside the program heap).
How the families prove it: an allocation's `allocated` gives `forall(objs,
same_obj)`, the second disjunct, so every primitive that only reads and
allocates proves it without a ghost step (the helpers that sit between
pass it on: `Primitive::allocate_double`, `Process::allocate_string_or_error`,
`copy_float_string`, `fixed_double_to_string`, `format_integer`,
`Object::mutable_byte_content`); the writers through
`mutable_byte_content`, whose copy-on-write branch writes the wrapper
instance after the program-heap check (`ro_kept_write` twice); fills of a
new array (time_info, get_real_time_clock, task_receive_message's system
message) by `ro_kept_write` on the new object; add_finalizer and
remove_finalizer change a key's header only outside the program heap.
The primitives that hand the heap back unchanged (`heap(objs, H)`) or
hold none state no extra conjunct.

Mutants (run.sh, one per rendering that proves the clause for a
primitive, 34, `ro-kept-*`; CONTRACTS.toml `mutants`): the primitive
writes field 0 of the process's null object when it is an array (a
program-heap object, which VeriFast knows only to be one of the heap's)
right before its last return, after its last allocation that can fail
(for a `return CALL;` only when CALL returned a heap object; blit
after its last call on every path, a success-path guard being beyond the
redux prover its rendering uses), so the retry rule does not see it and
`grows` keeps holding: each fails with `ro_kept`. (Checked once by hand for float_add: without the `ro_kept`
conjunct the mutant fails only for want of the `grows_trans` ghost step
of the extra write, which a field write satisfies.)

The 11 primitives with model-checker jobs only state it with
`CXXV_RO_KEPT` (harness/oom_clean.h, messages "ro_kept: "): snapshots,
taken before the call, of the arguments that can be program-heap
objects, compared after it on every path. For the resource primitives
(`harness/event_proxy.h`, `may_be_read_only`): every object but an
external byte array tagged other than RawByteTag, which the image check
refuses (spec `v2/image.rs` `ba_content`), so no program-heap object is a
proxy and the primitives must reject it unwritten. task_new: its code
argument; task_transfer: the boolean roots (program-heap objects, the
false object also passed as a would-be task); encode_error: either
argument (a program-heap object of arbitrary contents; its trace encoder
writes no heap object, encode-trace-*); process_send: its pid and type
objects (its payload goes to the encoder, which holds a fraction of the
heap, and transfers only byte arrays with an active finalizer, which no
program-heap object has: the image check refuses the bit, add_finalizer
leaves program-heap keys alone); timer.init takes no heap argument (a
program-heap byte array next to its proxy keeps its words). timer.arm's
deadline (a large integer it only reads) is compared by the job
timer-arm-deadline (`-DCXXV_DEADLINE_SNAPSHOT`: 183 s CPU at LP64, slow tier;
79 s at ILP32; branch proofs/ro-bytes). Mutants
(`cpp_violation`, one per family): ro-kept-timer-delete (the first
argument closed before the type check, an internal byte array included),
ro-kept-events-read-state (likewise), ro-kept-task-new (the code marked
with a finalizer after the allocation succeeded), ro-kept-process-send
(the pid marked before it is decoded), ro-kept-encode-error (the message
marked; `-DCXXV_RO_MUTANT` makes it the program-heap object).

The tally (contract_check.toit, [prim_readonly]; one line per primitive
of the untrusted set; before this branch: 11 at write sites, 12 heap
unchanged or none, about 74 `grows` only, 11 ESBMC without the clause, all
of them assumed): objects 97 verifast, 11 esbmc, 42 unreachable (the C++
behind the ports that never fall back), 0 assumed (timer.arm's deadline, a
large integer it only reads, is the one argument a job leaves out:
`uncovered`); bytes, on this branch, 14 verifast (no heap or a fraction:
task_has_messages, process_current_id, process_system_id, random,
gc_count, word_size, spawn_method, and, with `prims/read_slice.h`'s slice
lemmas taking a fraction, the seven that only read blobs:
blob_hash_code, hash_simple_json_string, string_length,
json_skip_whitespace, byte_array_is_valid_string_content,
byte_array_is_raw_bytes, string_at), 8 esbmc, 42 unreachable, 86 assumed.

Since branch proofs/ro-bytes the bytes column is: 97 verifast (every
rendered body: the heap predicate holds program-heap blob bodies at half;
the checker requires the model to say so, at most one process predicate
and no byte chunk of the contract's own), 11 esbmc (process_send since
that branch: its pid and type arguments are three words of a large
integer, an instance, a string or a byte array, compared; mutant
ro-bytes-process-send writes byte 0 of a byte-array pid; timer.arm: its
blob arguments are the proxy, compared; register_monitor_notifier: the
monitor is never dereferenced), 42 unreachable, 0 assumed (CONTRACTS.toml
`bytes_assumed`, empty; a primitive without evidence fails the check).
timer.arm's deadline, a large integer, is compared too since that branch,
by the job timer-arm-deadline (LP64 in the slow tier), so
no argument is `uncovered`. The 9 primitives that write bytes of an
existing object (byte_array_at_put, byte_array_replace, put_uint_*,
put_float_*, string_write_to_byte_array, byte_zap, blit) are `verifast`
like the others: they get a whole content chunk only for a destination
outside the program heap.

### The card clause (branch gc/generational-stage-e)

For the generational collector (verified/gc/GENERATIONAL.md, stage E):
**relied on since 2026-12-19** by the derivation clause E7 of a minor
collection (T1, in force by independent review; hosts' builds with
TOIT_SANDBOX_RUST_GC_GEN only). A minor
collection is sound only under the remembered-set invariant: every old,
writable object that holds a reference to a young object has the card of
its header marked in the GC's remembered set (GcMetadata,
src/third_party/dartino/gc_metadata.h: one byte per card of
CARD_SIZE = 2^CARD_SIZE_LOG_2 bytes, 32 words; the byte of address a at
`(a >> CARD_SIZE_LOG_2) + remembered_set_bias_`; marked =
NEW_SPACE_POINTERS). The clause, per C++ primitive an untrusted program
can reach: after the call, every object of the heap before it whose
reference words it changed has its header's card marked, and no card
byte was cleared (each stays as it was or becomes NEW_SPACE_POINTERS).
New objects need no mark: the allocator returns young objects (the C++
two-space heap marks an object it allocates in the old space at once,
`record_direct_old_allocation`, heap/young_allocation.render).

**The VeriFast statement** (model/objects.render):

    fixpoint bool refs_kept(list<void *> objs, fixpoint(void *, oinfo) H, fixpoint(void *, oinfo) H2) {
      return H2 == H || forall(objs, (same_obj)(H, H2)) || words_kept(objs, H, H2);   // words_kept: every object of the list keeps its o_words (recursive)
    }
    fixpoint int header_card(void *o) { return ((uword)o - 1) / GcMetadata_CARD_SIZE; }
    fixpoint bool card_marked(int k0, list<unsigned char> cs, void *o) {
      return k0 <= header_card(o) && header_card(o) < k0 + length(cs) && nth(header_card(o) - k0, cs) == GcMetadata_NEW_SPACE_POINTERS;
    }
    fixpoint bool marks_kept(list<unsigned char> cs, list<unsigned char> cs2)   // pointwise: cs2[i] == cs[i] || cs2[i] == NEW_SPACE_POINTERS
    fixpoint bool carded(list<void *> objs, fixpoint(void *, oinfo) H, fixpoint(void *, oinfo) H2, int k0, list<unsigned char> cs) {
      return H2 == H || forall(objs, (same_obj)(H, H2)) || forall(objs, (carded_obj)(H, H2, k0, cs));
    }   // carded_obj: o_words(H2(o)) == o_words(H(o)) || card_marked(k0, cs, o)

* "Writes no reference": `refs_kept(objs, H, H2) == true` right after
  `ro_kept` in the ensures of every rendered primitive that held `ro_kept`
  there (every object of the heap before the call keeps its words, the
  only words of `oinfo` that hold references: an instance's fields, an
  array's elements; a blob's length, external address and tag and a large
  integer's number are not references); the others hand the heap back
  unchanged or hold none. The proofs needed the parallel lemmas only where
  `ro_kept` needed one: `refs_kept_write` at the stores into new objects
  (time_info, get_real_time_clock, the decoder's system-message array; `mem
  false`) and at the finalizer bit (`o_words` unchanged), `refs_kept_trans`
  where `ro_kept_trans` composes.
* "Marks what it writes": the copy-on-write writers (byte_array_replace,
  put_uint_*, put_float_*, string_write_to_byte_array, byte_zap, blit, all
  through Object::mutable_byte_content) require `card_table(?k0, ?cards)
  &*& covered(process, objs, H, k0, length(cards)) == true` and ensure
  `card_table(k0, ?cards2) &*& marks_kept(cards, cards2) == true &*&
  carded(objs, H, H2, k0, cards2) == true`. `card_table` (model/card_table.h,
  shared with the collector's renderings: GcMetadata's fields, `card`,
  `table_address`, `published_card` moved there) owns the byte of every
  card of the published heap at its biased address, with the facts of the
  metadata setup check; `card_table_slot` with the existing
  `published_card_address` (remembered_card.render) shows that card k0 + i's
  byte is the published table's byte i (GcMetadata::remembered_set_for).
  `covered` is the clause's hypothesis about the caller: every instance
  outside the program heap (what the barrier can be called on) has its
  header's card among the bytes; the C++ establishes it by the metadata
  reservation covering every page of the heap. blob/mutable_byte_content.render
  verifies Instance::at_put again (renamed, like ffi's) with the real body
  of the barrier `insert_into_remembered_set<Instance*>` and the
  byte-level contract heap/remembered_card.render proves for the uword
  instance; the shared model's contract-only barrier (`ensures
  remembered_instance(address)`) is unchanged and still serves the fills of
  new objects, which need no mark. `barrier_card` proves that the card of
  the tagged address is the header's.

**The model-checker statement**: `CXXV_CARD(condition, what)`
(cxx/harness/card_clause.h, property group `card: `) with `cxxv::Cards<N>`:
N consecutive card bytes from an object's card on, each arbitrary at
entry, the bias set so that they are the table; `marked(o)` (the header
card's byte is NEW_SPACE_POINTERS), `none_cleared()`. task_transfer's job
(the one model-checker-only primitive that writes references into existing
objects: the stacks) states: no card byte is cleared; a stack whose words
changed is carded (snapshots of both stacks); the saved stack and a
started stack are carded; a task's stack field changes only to a smi. Its
main property ("dirty the saved stack and any newly started stack") now
holds for every initial card byte (it assumed zero bytes before: a wider
input, not a narrower one).

**Inventory** (the untrusted set, 150 primitives; tally:
`contract_check.toit`, CONTRACTS.toml `[prim_cards]`):

| Primitives | Reference store into an existing object | Barrier | Tool | Clause | Mutants |
|---|---|---|---|---|---|
| byte_array_replace, put_uint_big/little_endian, put_float_32/64_little_endian, string_write_to_byte_array, bitmap.byte_zap, bitmap.blit (8) | the copy-on-write instance's backing and is-mutable fields (Object::mutable_byte_content, src/objects_runtime.cc, `instance->at_put(0, new_backing)`, `at_put(1, true)`) | Instance::at_put marks `this` before the store (src/objects_inline.h) | VeriFast | carded + marks_kept | card-at-put-no-barrier, card-at-put-wrong-card, card-barrier-granularity |
| task_transfer | the target's stack (v2_start_task's frames); the saved stack (the core's writes) | marked after the frames (interpreter_v2.cc), at the switch | ESBMC, task-transfer (LP64, ILP32, ILP32-abi) | `card:` group | card-task-transfer-no-start-barrier (3 configurations) |
| the other 89 VeriFast-rendered bodies (arithmetic, floats, strings and byte arrays, arrays, time and platform, finalizers, receive) | none (array_new, array_expand, time_info, get_real_time_clock and the decoder store references into objects they allocate; add_finalizer/remove_finalizer change a header bit; byte_array_at_put, the writers above write bytes) | (barriered or none: not needed) | VeriFast | refs_kept | one per family: refs-kept-integers, -floats, -blobs, -arrays, -system, -finalizers; receive: none can be written (no argument, the roots are program-heap objects: ro_kept fails first) |
| process_send, task_new, encode_error, timer.init/create/arm/delete, events.read_state/register/unregister (10) | none (read: neutered byte arrays' length and address words, new task and stack, proxies are byte arrays) | — | ESBMC | **open**: the jobs have no `card:` group yet | — |
| the 42 C++ bodies behind Rust ports that never fall back (array_at_put, array_replace, list_add, rebuild_hash_index among them) | the Rust ports' stores are the verified core's (stage D, not here) | — | Verus (prims::never_falls_back) | unreachable | — |

**Cost** (2026-12-04, RUN_JOBS=6, RUN_MC_JOBS=1, the machine shared with
a gate run). Fast tier: 9 VeriFast mutants (both widths; card-* on
mutable_byte_content, about 10 to 16 s of proof per width plus its
rendering; refs-kept-* on small primitives, about 1 to 20 s per width),
2 model-checker mutants (card-task-transfer-no-start-barrier at ILP32,
84 s of CPU, and ILP32-abi, 57 s; at LP64, 328 s, it is in the slow tier), and the proofs: time_info, the slowest of the
refs_kept renderings (nine stores into the new array, `same_obj_write` at
each): 64/271 s in this branch's fast tier (31/73 s in an earlier gate on
a quieter machine; at one load, LP64 30.5 s against 28.3 s for the
rendering before the branch, so most of the difference is load); the others within their noise (decoder 23/24 s unloaded,
mutable_byte_content 10/9 s, put_bytes 29/23 s, blit 45/60 s). Slow tier:
card-task-transfer-no-start-barrier/LP64 (328 s of CPU, killed); task-transfer's jobs (already slow) with the card group:
LP64 466 s, ILP32 137 s, ILP32-abi 85 s (449 properties each).

No defect: every reference store into a possibly-old object that an
untrusted program can reach through C++ has its barrier (the full-gc
study's survey (e) read the same; this branch proves it for 140 of the 150
and lists 10 as open).

**The model-checker-only primitives** (branch gc/generational-stage-e2):
the 10 listed as open have their `card:` group. Each job states CXXV_CARD
over snapshots of every object of the heap it hands the primitive (each
keeps its words, or, a byte array, holds no reference word: EventProxy's
`refs_kept`) and gives no card table, so a card byte the primitive wrote
would be a write through an address that is no object of the job, a
pointer violation. The group is checked right after the read-only one, so
the existing ro-kept mutants keep their verdicts. task_new (the running
task) and encode_error (the current task and its stack) snapshot objects
the read-only clause does not: mutants card-task-new-running-store and
card-encode-error-task-store (ILP32) store a reference there. Elsewhere
(process_send, the timers, the events) the snapshots are the read-only
clause's and the card statement follows from it (an argument that is no
byte array can be a program-heap object, so ro_kept requires all its
words): CONTRACTS.toml `implied_by` names that ro_kept mutant and
mutation-coverage.txt says so for the card group; timer.init takes no heap
argument (its one snapshot is a static of the harness). Tally: 89
verifast, 8 verifast carded, 11 esbmc, 42 unreachable, 0 open.

**The hypothesis `covered` (review note).** What it assumes: for every
object o of the heap before the call that is an instance outside the
program heap, `k0 <= header_card(o) < k0 + n`, where `card_table(k0, cs)`
fixes `k0 = card(lowest_address_)` and `n = length(cs) =
card(heap_extent_)`: the header word lies in `[lowest_address_,
lowest_address_ + heap_extent_)` at card granularity. With it the writers
take `card_table` itself: the byte of every card of that range at
`table_address(k, remembered_set_bias_)`, and the published facts
(`lowest_address_` and `heap_extent_` card aligned, no wrap, `bias =
remembered_set_ - card(lowest_address_)` modulo the word). Today the C++
relies on the same thing implicitly: the barrier writes
`(o >> CARD_SIZE_LOG_2) + remembered_set_bias_` unchecked (the model's
contract-only barrier says `requires true`).

Who supplies it, and why it holds:

* The table is published once, before any process runs:
  `GcMetadata::set_up` -> `initialize` (gc_metadata.cc) covers
  `OS::get_heap_memory_range()` rounded out to whole pages (on the ESP32
  without SPIRAM less a malloc prefix of internal RAM), commits
  `remembered_set_` (`number_of_cards_` bytes) and sets
  `remembered_set_bias_`. `singleton_` changes only in `set_up` and
  `tear_down`; nothing republishes it, so there are no "pages added after
  publication" in the table's sense: pages are carved later out of the
  range it covers.
* Every chunk of a process heap comes from `ObjectMemory::allocate_chunk`
  (the only constructor call of `Chunk`, in `allocate_chunk_helper`;
  callers: the initial chunk (heap.cc), the spare chunk
  (two_space_heap.cc), the old space (object_memory_mark_sweep.cc), the
  Rust collector's pages (sandbox_gc.cc)). On hosts `OS::allocate_pages`
  hands out page runs of the reserved range `toit_heap_range` (os.cc),
  which is `get_heap_memory_range()`: job gc-host-pages (LP64, ILP32) ("a
  chunk created for the claimed run is in the metadata range"). On
  FreeRTOS builds `allocate_chunk` keeps only a run that
  `GcMetadata::contains_chunk` admits (whole run inside the range; the
  internal-RAM prefix is outside it): job freertos-chunk-admission (ILP32).
  `Chunk::Chunk` also stops the VM (FATAL, release builds): on hosts
  (since branch proofs/review-mainline) when `contains_chunk` does not
  admit the whole run (the same exact check of start and end; before, the
  start alone was checked, by `in_metadata_range`, whose end bound is
  inclusive): job gc-host-pages ("a run that leaves the metadata range is
  refused", for every run that starts inside the range or at its end and
  ends past it; the mutant gc-host-pages-start-only, the old check, is
  killed); on FreeRTOS when the start is not `in_metadata_range` (the
  admission above has already checked the whole run).
* From an admitted run to the clause: `chunk_card` (proved on this branch,
  model/card_table.h, in blob/mutable_byte_content.render): every address
  of a run with `start >= lowest`, `start - lowest <= extent - size` has
  its card among the table's.
* The table's placement and commit: gc-metadata-layout (ILP32, the
  ESP32 and EC618 variants; LP64 known no verdict), gc-metadata-commit,
  gc-metadata-access; the barrier's byte and `published_card_address`:
  heap/remembered_card.render.

Where an object can lie outside the table, and why `covered` still holds
or what it then means: (1) the program heap (image in flash or a mapped
file): excluded by `in_program_heap` (`mutable_byte_content` refuses it
before any store; no barrier on it); (2) external memory (the content of
external byte arrays and strings, malloced or mapped): no object header
lies there, the barrier marks the header, which is in a chunk; (3) objects
that are no instances: not constrained (the writers' barrier is only on
instances; arrays and stacks are the core's and the interpreter's
business); (4) a page source that hands out memory outside the published
range (a new port, SPIRAM mapped after `set_up`): `covered` would fail,
and so would the C++ barrier (an unchecked write outside the table),
independent of the card clause; but no chunk is made on such memory on
any platform: hosts and FreeRTOS builds check the whole run at run time
(the `Chunk` constructor's `contains_chunk` on hosts, a host
`allocate_pages` not from `toit_heap_range` included; `allocate_chunk`'s
admission on FreeRTOS) and stop the VM or reject the run, so only a new
port whose `allocate_chunk` skips the admission could make one.

What is not backed by a job or a proof (review): that every object of a
process heap lies inside a chunk of that heap (the `heap` bridge, TRUSTED.md
V2); that `singleton_` is not written after `set_up`; on EC618 that its build defines
`__FREERTOS__` (so that the admission loop is compiled in), which this note
did not check. A cheaper statement for the consumer (E7) would replace
`covered` by "every page of the minor heap is admitted" (the glue's `otab`
and `ftab` pages, checked at run time like `check_ftab`) and derive the
per-object bound with `chunk_card`.

### The message format (branch ipc/prove-assumptions)

Until this branch the message proofs rested on seven named assumptions:
the encoder's `two_pass_room` (the write pass writes no further than the
size pass counted: the writers did not check the buffer) and six of the
decoder's (`ipc_begin`, `ipc_room`, `ipc_pointer`, `ipc_external`,
`ipc_length`, `ipc_end`: an inter-process message is the encoder's output,
so a decoder whose bound was INT_MAX reads in step with what was written,
and the raw pointers and lengths of out-of-line strings and byte arrays in
the encoding are the message's blocks). Proving them meant a ghost encoding
shared by both passes and by the decoder (estimated 5-7 days, then 3-4
more). Messages never leave the device, so the format was changed instead
(src/messaging.h, "The format of an inter-process message"), and every one
of the seven is now a run-time check that VeriFast proves sufficient:

```
offset 0       uint32  L, the length of the encoding
offset 4       uint32  k, the number of out-of-line blocks (at most 8)
offset 8       k pointers (the blocks: malloced copies, transferred
               external byte arrays), then k uint32 content lengths
offset 8+k*(W+4)  L bytes: the encoding; an out-of-line string or byte
               array is only its tag, its content is the next block
```

| Assumption | Replaced by (proved) |
|---|---|
| `two_pass_room` | every writer checks its room: `write_uint8` writes only below `capacity_`, `write_bytes` (inline content, the TISON marker, doubles and large integers) only a whole run that fits, `write_block` a table entry only below the table's size (`table_size_`, from the size pass's count of externals); the constructor gives the write pass the encoding's room of the buffer after the header and the table (none when they do not fit); `finish` writes the header only after checking that the encoding fit and that the table was filled, and TisonEncoder::encode returns `fits()`. The encoder proof's `enc_out` owns exactly the buffer (`uchars_` of the room, `chars_` of the header and the table); nothing is assumed of the two passes agreeing: a write pass that does not fit fails (create_error_object, MESSAGE_OOM for the external handlers) and is not sent. Mutants encoder-byte-room, -bytes-room, -table-room, -header-room, -finish-room |
| `ipc_begin` | the decoder's constructors read the header (`read_header`): a count above 8 or a length above MESSAGING_ENCODING_MAX_SIZE is malformed (status set, nothing read); `msg_head` is the header and the table as typed chunks (`uints`, `pointers`), half of it with the decoder (`ipc_own`), half with its caller. Mutants decoder-header-count, -header-size |
| `ipc_room` | the encoding's length is the decoder's `size_`: the IPC path is bounded like TISON's (every reader checks the cursor against it; the IPC-only disjuncts of the readers' contracts are gone) |
| `ipc_pointer` | `read_block` hands out table entry j, checked against the table's length (`blocks_read_ < block_count_`); the ownership of block j comes from the message (`msg_blocks(drop(j, ps))`). Mutant decoder-block-table-bound |
| `ipc_external` | `read_block` checks the entry's length against MESSAGING_ENCODING_MAX_SIZE before the external string or byte array is allocated over it. Mutant decoder-block-length (the encoder: `encode_bytes_external` refuses such data, sender-block-length) |
| `ipc_end` | `decode` checks that a success took every block (`blocks_read_ == block_count_`; decode's postcondition gives `k == n`, dec_finish needs it); the external handlers' decoder checks that the data is the message's only block, or inline with no block (decode_external_data's postcondition: `n == (copied ? 0 : 1)`). Mutants decoder-blocks-left, -external-only-block, -external-inline-no-block |
| `ipc_length` | MessageDecoder::deallocate no longer walks the encoding: it frees the k blocks of the table and the buffer. Mutants deallocate-double-free, deallocate-leak |

What remains of the seam is ownership, not content. A message
(`msg_whole(m)`) is its buffer (`msg_buf`: the malloced block, the header
and table, the encoding of L initialized bytes and the rest of the block)
and the blocks of its table; the mailbox model and the arguments slots hand
it from the sender to the receiver (trusted like the scheduler, as before).
The receiver's READS need nothing more: they are safe for any encoding of any
header with any table. The objects it makes around the blocks do need more
("What a message holds" below; until branch core/string-content-2 this said
"nothing more", which was wrong). On the sender side the external handlers' proof
(`sender/`) builds the message with the header and the table (its
`sys_msg` stands for `msg_whole` as before: the trusted mailbox seam); the
encoder proof (`encoder/`) shows that the general encoder's writes stay in
the buffer it is given. process_send and spawn, which give the encoder its
buffer (malloc of the size pass's `buffer_size()`) and hand the message to
the scheduler, are not rendered (as before).

The cost: 8 bytes of header per message (included in neither the message
size quota nor the mailbox accounting, which count the encoding and the
out-of-line data as before) and 4 bytes per block on 32-bit devices (W + 4
in the table instead of the old in-stream pointer and length cardinal: on
LP64 the table entry is 12 bytes, the old in-stream field 9-13). The
deallocation of a message reads only its header (no walk). Measurements:
/home/flo/work/opentoit-sandbox-artifacts/ipc-proofs/README.md.

### What a message holds (branch core/string-content-2)

The decoder makes a long string or byte array around a block of the message
(`ObjectHeap::allocate_external_string`, `_byte_array`; src/heap.cc is not
rendered, so their contracts are assumed). Until this branch those contracts
took a block whose bytes could be unwritten (`chars_`) and did not relate the
object's length to the block's size: a string of 4999 bytes over a block of 10
verified (the independent review of core/string-content found both). The code
was right, by reading the encoder; the decoder cannot check either fact, since
it sees only a pointer and a length.

Now (`decoder/external_blocks.h`) the contracts take `msg_block(p, l, str)`: a
malloced block of at least `l` bytes, `l + 1` for a string (the terminator,
which the function reads and may write), all of them written. The decoder
gets it from the message: `msg_whole(m)` (`model/message_format.h`) says that
block j has the size table entry j states and is written, and that the
encoding is of the format: the automaton `mrun` reads it as nested arrays and
maps, and the j-th out-of-line tag (`mkinds`) says whether block j is a
string's. The decoder's proof keeps its cursor in step with that automaton.

Who writes the encoding: only the VM's encoder. No primitive takes the bytes
of an inter-process message from a program; `tison_decode` takes bytes from a
program, and there an out-of-line tag is malformed. The producers' proofs:

* `encoder/`: a write pass that succeeds has written an encoding of the
  format and a table of owned blocks (`enc_done`: `ebuf`, `eblocks`):
  `encode_copy` mallocs, copies every byte and writes the terminator of a
  string; a transferred byte array's entry is its external address and
  length. `msg_made` (`model/message_format.c`) turns that, with the
  transferred blocks taken out of the heap, into `msg_whole`.
* `sender/`: the C API's messages are `msg_whole` when they are given to the
  scheduler, from a caller's block of `length` written bytes.
* `external-string`, `external-string-unwritten`, `-beyond-block`,
  `-no-terminator`, `external-byte-array-beyond-block` (run.sh): one use of
  the contracts that must verify and four that must not (`-unwritten` and
  `-beyond-block` are the review's proofs of concept).

By reading or by other jobs, not by these proofs: that process_send, spawn
and the other callers of the encoder (not rendered) send only a message whose
encoding succeeded; the detachment of the transferred arrays in take_buffer
(ESBMC jobs `encoder-handoff` and `byte-array-neuter`); that the mailbox
hands on what it was given; the bodies of the two allocation functions
(their contracts are assumed, `decoder/external_blocks.h`); that malloc's
result is named by its address (`model/c_malloc.h`, `by_address`: an
assumption about the C library and the compiler, which `msg_block` carries
for every block of a message); that a transferred byte array's memory is a
malloced block of its length, all written (the encoder has its address and
length only; no invariant of the heap says who made an external byte array);
that the GC frees nothing of an object whose finalizer bit is clear (a
failed decode's objects; the block itself is given back by proof since
branch core/alloc-union, on this line since integration round 5, "The externals' ownership"); the
effective type of words written with memcpy (`words_typed`).

`ipc-tree-disposal` (`decoder/ipc_disposal.render`: a description of an
encoded value as a tree of nodes and the writers' lemmas producing it, to
discharge `ipc_length` for the deallocation walk) is retired with the walk:
deallocate no longer reads the encoding. The cardinal round trip it also
covered is the ESBMC job `ipc-cardinal-wire` (every machine word).

Past bugs of the upstream series #3361-#3382 in the covered code are
mutants (byte_content depth 357d1127, the encoder bounds f708ad5d, the
UTF-8 bounds 07c24665, the string_write memmove af4ba7ab, the decoder's
nesting and cardinal shift of #3362); those in the units not attempted
(encoder recursion and buffer overflow of #3373/#3374 are in the encoder
proof's checks but have no mutant of their own, encoding size truncation
of #3378, malformed system messages of #3381) become mutants with them.


## Findings

Branch audit/device-abi-layout (the device ABI; "The device ABI" below):

* **The oom_clean and ro_kept snapshots did not see every write** (FIXED
  in the harness, `harness/oom_clean.h`; no VM change). `cxxv::Snapshot`
  compared an object word by word through a `const uword*`, sizeof(T)
  bytes long. Two ESBMC 8.6 behaviours made it blind:
  (1) a word read at a non-zero offset of a struct whose members there are
  narrower than a word (a bool, an uint8 or uint16; at LP64 also an uint32)
  reads the struct's first bytes (the counterexample's byte_extract
  offsets are 0..3 for `w[1]`); a write to such a member was not seen;
  (2) ESBMC lays out structs itself (int64, uint64 and double 8-aligned
  also for i686, where Clang's sizeof aligns them to 4; classes with
  virtual functions otherwise than the Itanium ABI), and sizeof(Process)
  bytes end before Process's last members in ESBMC's object at every
  width (at LP64 too: ObjectHeap's TwoSpaceHeap holds polymorphic spaces).
  So a primitive that, on its out-of-memory path, set
  `Process::heap_stats_requested_` (a bool) or `Process::current_bcp_`
  (the last member) passed "the caller process is unchanged" at LP64 and
  ILP32: the mutants `timer-init-oom-heap-stats` and `timer-init-oom-tail`
  verified before the fix and are killed after it (LP64, ILP32,
  ILP32-abi). The snapshot now assembles each word of a struct from its
  bytes (an array of word-sized scalars, which ESBMC reads right, still
  word by word: bytes there cost encode-trace-format1/LP64 its 1800 s) and
  covers ESBMC's extent of the object (the distance to `object + 1`, at
  most twice sizeof(T), asserted); `snapshot-reach` (harness
  snapshot_reach.cc: a bool, uint8, uint16, uint32 after a word, the
  members after an int64 and a double, a polymorphic class's members) fails
  at every width with the old snapshot and passes with the new. The
  properties of every job that uses a snapshot were rerun (fast tier in
  full). No VM defect behind it: every property still holds.
* **ESBMC 8.6's `--funsigned-char` does nothing** (its Clang invocation
  does not get the flag; `-funsigned-char` as one word, through its `-f`
  passthrough, does). And its `--32` jobs mix two layouts: Clang's i686
  sizeof, offsetof and alignof with ESBMC's own 8-aligned placement of
  64-bit members (a byte write at `offsetof(S, x)` does not reach `x`).
  `-Wp,-malign-double` (Clang's preprocessor-and-front-end options pass
  through ESBMC's `-W`) makes both the devices' layout. The ILP32-abi
  variants use both flags.
* **The EC618 has no sandbox heap floor** (not a proof gap: a fact the
  branch comparison on the EC618 shows). `Process::sandbox_heap_floor`,
  `sandbox_growth_headroom` and `system_free_bytes` are 0 under
  `TOIT_FREERTOS` without `TOIT_ESP32`: the floor guarantee the ESP32 jobs
  prove does not exist on an EC618 firmware with sandboxes (its
  `EC618_SANDBOX` defaults to OFF). The jobs cover the EC618's case (the
  hosts' symbolic floor includes 0).
* **The EC618 packs small enumerations into a byte** (its ARM EABI GCC
  defaults to `-fshort-enums`; the ESP32 chips and i686 do not):
  `ObjectHeap::owner_` and `PrimitivePolicy::owned_` sit at other offsets
  than in every other configuration. No proof reads an enumeration
  through its bytes or takes its size (device-layout.txt); the EC618's FFI
  structs agree between its C++ and its Rust (`layout-device`, which now
  checks the EC618 too: before, its FFI layout was compared nowhere).

No device variant failed: every property proved in the i686 model holds
in the ILP32-abi model (the devices' struct layout and unsigned char).

Branch proofs/primitive-leftovers (the device configuration):

* **A local time the ESP32 cannot convert was the timestamp -1** (FIXED
  here, src/primitive_core.cc `seconds_since_epoch_local`). The device
  detected a failed mktime by errno (cleared before, tested after), but
  ESP-IDF's newlib (the toolchain's libc.a, mktime.c:174) fails for a
  `tm_year` outside [-10000, 10000] without setting errno, before it
  stores the weekday. So `Time.local 13000 1 1` on a device was
  1969-12-31T23:59:59 local time instead of the null the primitive
  returns for a date the C library cannot convert. The weekday sentinel
  the host uses holds for newlib too (the weekday is stored once, on
  success), so the ESP32 now uses it: the device compiles the proved text
  (device-differences.toml lists no difference for it any more).
  Regression tests: tests/time-local-range-test.toit (every platform:
  null or the date asked for) and tests/hw/esp32/time-local-range-test.toit
  (the device: null for the years newlib rejects; not run here, no
  hardware). Upstream has the errno test on every platform but Windows.

Branch ipc/prove-assumptions (the message format, "The message format"):

* **The external handlers sent a truncated RPC error reply** (FIXED
  here). encode_rpc_reply_external returned false for an exception string
  longer than MESSAGING_ENCODING_MAX_INLINED_SIZE after it had written the
  array tag, its length 4, the id and `true`; ExternalSystemMessageHandler::
  reply_rpc ignored the result of both passes and sent the five bytes. The
  receiver (a Toit process: task_receive_message, the decoder's bound
  INT_MAX) decoded an array of four elements from them and read past the
  malloced buffer. Reachable by native code through toit_msg_request_fail
  with a long error string. Now reply_rpc and send_ check both passes and
  finish(): such a reply is not sent (MESSAGE_OOM), and the decoder is
  bounded by the header anyway.
* **The snapshot launcher used a buffer its write pass had failed on**
  (FIXED here, src/resources/primitive_snapshot.cc, host only): it ignored
  the result of the write pass (a failed malloc of a copy) and handed the
  partly written, partly uninitialized buffer to the new process as its
  arguments. Now it returns the encoder's error.
* **Data of the external handlers was not checked against the size
  limit**: encode_bytes_external took any length (toit_msg_notify's int)
  although the decoder assumed (ipc_external) a content length below
  MESSAGING_ENCODING_MAX_SIZE. Now it refuses such data (the table holds
  uint32 lengths below the limit; mutant sender-block-length).
* **A message with a block left over leaked it in the external
  handlers**: ExternalSystemMessageHandler::run frees only the buffer
  after decode_external_data succeeds; the data was the first out-of-line
  value, so a further block (not producible by the encoder for such data,
  but not excluded by a proof) leaked. Now the data must be the message's
  only block (or inline data with none): decode_external_data's contract
  says so (`n == (copied ? 0 : 1)`).

Wave 12 (the install-time checks proved, the tested-only retry
classifications, the reachable contract-only fallbacks):

* **The install-time check of the builtin classes accepted a builtin class
  id that no object header can hold** (FIXED here, src/verifier_v2.cc
  `builtin_class_error`; found by the VeriFast proof of
  `V2Verifier::builtin_classes_error`, `loader/builtin_classes.render`).
  An object's header is a smi holding the class id above the class tag
  and the finalizer bit (`HeapObject::_set_header`), so on a 32-bit VM a
  class id is below 2^25; the check (and the verifier's conversion before
  it) bounded a builtin id only by the class count. A program with more
  than 2^25 classes (a class-bits table of 64 MB and a dispatch table of
  at least 128 MB inside the image) could name a builtin class, say its
  array class, that every array allocation then gives a header whose
  class id field overflows the smi. The model's `prog_ok` states ids below
  `MAX_CLASS_IDS` (2^25 on ILP32, 2^31 on LP64: the C++ keeps class ids in
  ints), and the proof failed there. Now every builtin id is at most
  `Smi::MAX_SMI32_VALUE >> CLASS_ID_OFFSET` (the 32-bit header's bound, on
  both word sizes). Not reachable on the ESP32 (flash of at most 16 MB);
  on a 32-bit host in principle. Regression test:
  tests/ctest/program-image-validation-test.cc (each of the 23 builtin ids
  set to 2^25 is refused with "too large for a header", called directly:
  the conversion refuses an id at or above the class count first).
  Mutant builtin-classes-header. Upstream master: no install-time
  verification and no format 2 (n/a).
* **The format-1 verifier read a builtin class id as an `int`: on a 64-bit
  VM an id of 2^32 + k passed as k** (FIXED here, src/verifier.cc
  `check_builtin_classes`; found while comparing it with the format-2
  check above). `int id = Smi::value(b.id)` truncated the smi's value, so
  the range and tag checks looked at class k while the VM then used the
  real id (`class_bits[2^32 + k]`: a read far past the class table, e.g.
  in `Program::instance_size_for`). Reachable by an untrusted format-1
  image on a 64-bit host with `-Xuntrusted_format1` (an opt-in, since
  removed: untrusted format 1 is refused by every build; the
  format-2 conversion compares the whole id with the class count, and the
  devices are 32-bit). Now a word. Regression test:
  tests/ctest/program-image-validation-test.cc ("builtin class id above
  2^32": accepted by the format-1 check before the fix). Upstream master:
  no src/verifier.cc (n/a).
* `builtin_classes_error` was restructured for the proof (the same checks
  in the same order and the same messages): one call of a static helper
  per builtin class instead of a table of anonymous structs walked by a
  range-for (no rendering rule for either), and the roots' half moved to
  `V2Verifier::builtin_roots_error` (v2_verify calls it after the classes
  passed: its reads presuppose the classes' facts, and its lambda with
  parameters has no rendering rule).

Wave 11 (what the install-time checks pin in a program image; the
argument objects of the primitives without a body proof):

* **A program image could carry external byte arrays that the C++ takes
  for native objects or reads at address 0, reachable by any untrusted
  flash image** (FIXED here, verified/vmverify/src/from_vm.rs and
  src/verifier.cc `walk_heap`). An image is installed word for word
  (src/resources/image.cc, the flash registry's allocate) and verified in
  place (`V2Verifier::install_verdict`). The format-2 conversion modeled an
  external byte array with another tag than RawByteTag, or raw bytes at a
  null address, as an opaque object and accepted it; the format-1 heap walk
  checked only the address range. What the C++ then did with such a
  literal: a resource-proxy tag makes the proxy-decoding ARGS of
  src/primitive.h (`MAKE_UNPACKING_MACRO`: tag in range, then
  `as_external<T>()`) take the address word for a pointer to a native
  object of that type, for the timer and events primitives of the
  untrusted set (`timer.arm`, `timer.delete`, `events.read_state`, ...:
  their ESBMC checks assume "an open, correctly tagged proxy points to a
  live native object of its declared type", which nothing established for
  a proxy an image brings); a MappedFileTag makes byte_array_at and
  byte_array_length read the content in place; raw bytes at address 0
  with a nonzero length make the blob decoders return (null, length), so
  byte_array_at and the blob primitives read from [0, length) (a neutered
  array, the only runtime byte array without an address, has length 0).
  A snapshot cannot express either (the snapshot reader writes RawByteTag
  and an address in the image, objects.cc `ByteArray::read_content`). The
  allow-list now: an external byte array of a program image has the raw
  tag and a non-null address with its content in the image (what the
  snapshot reader makes for the byte arrays above
  SNAPSHOT_INTERNAL_SIZE_CUTOFF); everything else is refused at install
  and at launch. Upstream master: no install-time verification and no
  untrusted programs (n/a).
* **The finalizer flag of a program-heap object came from the image or the
  snapshot, and the message encoder hands an external byte array with it to
  the receiver** (FIXED here, same files). The snapshot reader copies an
  object's header word as the snapshot gives it (src/snapshot.cc
  `read_object`), the flash image as it is, and neither verifier looked at
  bit 4. `MessageEncoder::encode_byte_array` transfers an external byte
  array whose `has_owned_external_memory()` holds (external and flagged):
  for a program-heap literal above 1024 bytes the receiver would own a
  pointer into the program image and free it, and the sender's
  `ByteArray::neuter` would write into the program heap. Round 3's crafted
  heap `str-finalizer-bit` (the flag on a string literal) ran; on a large
  byte-array literal sent by `process_send` it is this. Now no object of a
  program image may have the flag (layout.rs `FINALIZER_BIT_OFFSET`, a new
  LAYOUT.toml fact). Upstream master: the same snapshot reader and encoder
  (yes; upstream runs only trusted programs).
* **The install read the program's tables wherever the image pointed**
  (FIXED here, src/verifier_v2.cc `V2Verifier::image_layout_error`). The
  Program's List and Table fields (bytecodes, literals, globals, dispatch
  table, class tables) and the method table literal are words of the
  image: with the relocation bit an offset into it, without it any
  address. `is_format2`, `V2MethodTable::compute` (the last literal's
  header and content), `v2_program_tables` and the conversion (which
  borrows the tables in place; its safety comment: "Every pointer of `p`
  must be valid for its length") read them before anything checked them,
  so a crafted image made the install read outside the image, and a table
  at an absolute address in RAM is neither verified memory nor immutable
  after the verdict (the globals are copied from it at every launch). Now
  every table, the last literal and the method table literal it holds lie
  inside the image (raw bytes, non-null), checked first by
  `verify_installed`, and again by `v2_verify` and
  `V2Verifier::verify(program, trusted)` for programs read from a snapshot
  (which has them inside by construction). Upstream master: n/a.
* **Format-2 programs' builtin classes and roots were not checked**
  (FIXED here, `V2Verifier::builtin_classes_error`, called when the
  verifier accepts a program). The VeriFast model's `prog_ok`
  (model/objects.render: "What VerifierImpl::check_builtin_classes
  (src/verifier.cc) establishes for an accepted program"; a precondition of
  every proof that decodes a blob, a list or a map) was established only
  for format 1: the format-2 verifier checks the classes the verified core
  allocates or dispatches on (`tables_ok`, verified/spec/src/v2/verifier.rs:
  object, stack, double, smi, exception, task), not the tags and field
  counts of List_, Map, the slices, CowByteArray_, LargeArray_, the array,
  string and byte-array classes, nor the roots. A program brings its own
  core library: one whose List_ has no fields and whose code never reads
  them makes list_add write field 1 past the instance (and the decoders,
  the encoder and the interpreter's fast paths read past slices and maps);
  one whose array class is an instance class makes `Array::cast` read a
  field as a length. Now the format-1 checks run for format 2 too: every
  builtin class id is a class with its tag, the classes whose fields the
  C++ reads have at least those fields, null, true and false are the
  oddballs of their classes, empty_array is an empty array,
  out_of_memory_error an exception, the string roots strings. Of the 34
  class edits the test makes, the method or heap check refuses 31 first
  (the fixture's code uses those classes); the stack, large-integer and smi
  classes with another tag and six root edits were accepted before
  (checked by running the test without the new check). Round 3's heap
  battery: `null-as-true` and four Exception_ roots of another class
  (`exc-as-list`, `-largearray`, `-cowbytearray`, `-rpcexception`) ran and
  are refused now (review/red-team/round3/repro/heap-results.txt updated).
  Upstream master: n/a (format 1 only, which has the checks).
* Observation, fixed: blob_index_of's SSE loop (x86-64 hosts) indexed with
  an `int`: a blob above 2 GB would wrap the index and read before the
  blob (a word now). Unreachable for untrusted programs (the port runs the
  C++ only for opaque, hence empty, byte arrays) and on the ESP32. No
  regression test (it needs a 2 GB byte array). Upstream master: the same
  code (yes).
* Observations, not changed: float_to_raw32 converts a double outside the
  float range to float (undefined in C++, infinity on every target; not a
  memory access). The pilot entries `int-parse` and `int64-to-string` of
  verified/cxx/run.sh do not parse with ESBMC 8.6 (`fpclassify` in
  float_to_string, a line this wave did not touch).

What the install-time checks require of each program-heap object that
carries a tag or wraps native state (format 2: the conversion
verified/vmverify/src/from_vm.rs and the verified heap check
`x_loaded_ok_stream`, verified/spec/src/v2/heap_check.rs, run by
`toit_vmverify_verify` for an install and a launch; format 1:
src/verifier.cc `walk_heap`):

| Object kind | Requirement | Where enforced | Wave 11 |
|---|---|---|---|
| every object | smi header, class id in the class table, tag equal to the class's tag | from_vm.rs `object`; walk_heap | - |
| every object | no finalizer flag | from_vm.rs `object`; walk_heap | added |
| external byte array | raw-bytes tag, non-null address, content inside the image | from_vm.rs (BYTE_ARRAY_TAG); walk_heap | tag and address added (range was checked) |
| internal byte array | content inside the image | from_vm.rs `Image::bytes`; walk_heap | - |
| string (internal, external) | content and terminator inside the image; well-formed UTF-8 | from_vm.rs `string_bytes`; heap_check `x_utf8_ok`; walk_heap | terminator added to walk_heap (format 1 had none); UTF-8 is format 2 only |
| string hash field | nothing (any value; string_hash_code returns it, no memory depends on it) | - | - |
| instance of a builtin wrapper class (slices, CowByteArray_, List_, ListSlice_, Map, LargeArray_, Tombstone_) | its class's field count; every field a smi or an object of the image; the fields' values are not pinned (the C++ checks them: the decoders, list_add, the encoder) | from_vm.rs, heap_check `x_loaded_obj_ok`; walk_heap | the classes' tags and field counts added for format 2 (builtin_classes_error) |
| lambda, lazy initializer | the method id field | format 2: the verifier's method checks; walk_heap `check_heap_method_ids` | - |
| stack | none in a program image | from_vm.rs (no STACK_TAG); walk_heap (tag not allowed) | - |
| task | none in a program image (only the builtin task class has TASK_TAG) | heap_check (builtin task class refused), `x_task_class_ok`; walk_heap (tag not allowed) | - |
| double, large integer | any payload (a large integer in the smi range is not refused; no memory depends on it) | from_vm.rs reads the payload inside the image | - |
| oddball | the null, true and false roots are the oddballs of their classes | format 2: builtin_classes_error; format 1: check_builtin_classes | added for format 2 |
| the Program's tables | inside the image | `image_layout_error` (both formats at install) | added |

Tests: tests/ctest/program-image-validation-test.cc compiles a fixture
with a 1100-byte byte-array literal and an 1100-byte string literal
(both external), reads it as the snapshot reader does, edits one field of
the program heap or the Program at a time, and checks that
`V2Verifier::install_verdict` (an untrusted image's install),
`V2Verifier::verify` (an untrusted launch) and, for a format-1 build of
the fixture, `Verifier::verify` with the untrusted rules refuse it and name
the reason: 12 external tags, address 0, the finalizer flag on four kinds
of object, a string without its terminator, every table moved outside the
image or misaligned, the method table literal with another tag, at
address 0 or outside, 34 builtin-class edits and 6 root edits; the original
is accepted before and after. Without the fixes the heap edits give 69
failures (format 2 accepted every one but the missing terminator, format
1 every one), the edits of the method table literal crash
V2MethodTable::compute (a read at address 0), and the 3 class and 6 root
edits above are accepted. vmverify's unit tests cover the conversion
(`models_external_byte_arrays_as_the_core`, `rejects_the_finalizer_flag`).
The gate runs the ctest in its ctest-host part and the unit tests in
check.sh's vmverify section.

The arguments of the 28 reachable contract-only primitives (behind the
Rust ports, no body proof: blob_equals, blob_hash_code, blob_index_of,
byte_array_at, byte_array_length, compare_simple_json_string,
float_to_raw, float_to_raw32, hash_simple_json_string,
json_skip_whitespace, large_integer_and, _or, _xor, _shift_right,
list_add, number_to_integer, raw32_to_float, raw_to_float,
size_of_json_number, smi_add, _and, _multiply, _or, _subtract, _xor,
string_from_rune, string_length, string_rune_count), the message
encoder's object walk (process_send's ESBMC proof takes the traversal as
a contract) and the proxy decoders of the timer and events primitives,
reviewed for every property of an argument object their memory accesses
depend on:

| Dependency | Primitives | Classification |
|---|---|---|
| slice bounds, the wrapped object's kind, a CowByteArray_'s backing, an external byte array's tag | the 9 Blob and StringOrSlice arguments (blob_*, compare/hash_simple_json_string, json_skip_whitespace, size_of_json_number, string_length, string_rune_count), the encoder's `encode_copy` | validated by the primitive: the proved decoders (`blob/byte_content.render`, `blob/mutable_byte_content.render`), then explicit offset checks against the decoded length |
| the slice and CowByteArray_ classes have the fields the decoders read | the same | was missing for format 2 (`prog_ok`), now builtin_classes_error |
| an external byte array without an address has length 0 | the same, byte_array_at, byte_array_length | runtime: the allocator and `ByteArray::neuter`; program image: was missing, now from_vm.rs / walk_heap |
| UTF-8 structure of string contents | none of these decode sequences (string_rune_count counts lead bytes; the json primitives compare bytes); the encoder validates a restricted sender's strings itself | validated where needed (string_at, wave 10; `encode_copy`) |
| a mapped file's or a proxy's tag and address | byte_array_at, byte_array_length (MappedFileTag), the timer and events proxy ARGS | runtime proxies are made by the C++ only (`set_external_address<T>`); program image: was missing, now refused |
| List_ has fields 0 and 1; size against the backing's length; the backing's class; a large backing's structure | list_add | size, class and program heap validated by the primitive (`Interpreter::fast_at` checks the LargeArray_ classes, sizes and that each vector is smaller, and gives up after 8 nested vectors); the field count was missing for format 2, now builtin_classes_error |
| list size against backing length, slice bounds, map backing, class ids before casts, nesting and size | the message encoder | validated by the encoder (`encode_array`, `encode_list`, `encode_map`, the nesting and size limits); the builtin classes' tags and field counts were missing for format 2, now builtin_classes_error |
| boxed number kinds | the 15 number primitives | validated by the ARGS macros (`is_large_integer`, `is_double` by tag); no other object structure |
| lengths fit a smi | string_length, string_rune_count, the json primitives | program image: content inside the image (from_vm.rs); runtime: the allocators' bounds |

Missing and now added: the four items above (program-image byte arrays,
the finalizer flag, the table layout, the builtin classes and roots). The
Rust ports' `requires` clauses (verified/core/src/prims) state
representation facts only (`heap_inv`, `heap_model_ok`, `args_rel`: one
address per object, bodies agree with their class tags), no fact about
library-maintained structure; the VeriFast contracts' `prog_ok` was the
one such fact without a check (above). No body proof was added: the
changed code is the install-time checks (C++ over Program memory, no
model yet) and blob_index_of's SSE loop (intrinsics).

Wave 10 (the fallbacks of the allocating ports, the receive primitives'
heap part, the tested-only retry classifications):

* **string_at read past the end of a string that is not valid UTF-8,
  reachable by untrusted programs** (FIXED here, src/primitive_core.cc;
  reported by the agent that proved which ports never fall back). For a
  lead byte at index i the C++ read as many continuation bytes as the lead
  byte announced (`bytes_in_utf_8_sequence`: up to 4 for the lead bytes a
  string can hold, 8 for 0xff, with a negative shift count in
  `payload_from_prefix` for 0xff) without looking at the string's length;
  the comment said "String contain only verified UTF-8". The Rust port of
  string_at declines exactly these strings (a lead byte of 0xf8 or more, or
  one whose sequence runs past the end) and leaves them to the C++. Such
  strings exist in an untrusted process: the loader checks the program's
  string literals (`heap_check.rs`, "a string literal isn't valid UTF-8"),
  but nothing checks the strings a program makes. A program brings its own
  library, the loader checks the builtin classes' shapes, not their code,
  so its StringSlice_ can cut a character (the SDK's constructor checks the
  boundaries, `StringSlice_ "a€" 0 2` in a library without the check does
  not), and string_add or concat_strings (the Rust ports and the C++ alike)
  copies the cut bytes into a new string. For a string "aaaaaa\xe2" (7
  bytes: content and terminator fill the internal string's words) `t[6]`
  read the terminator and the first byte of the next heap object and
  returned 6 bits of it (`at=8194` on x86-64 before the fix); for an
  external string the bytes after the malloced block. Fix: a lead byte
  whose sequence is longer than 4 or longer than what is left of the
  string (`n_byte_sequence > receiver.length() - index`, in word: the
  first version of the fix, `index + n_byte_sequence` in int, can overflow
  on a 64-bit VM for a string above 2 GB; VeriFast rejected it) gives null,
  as a continuation byte does; the continuation index is a word. A debug
  build's `ASSERT(c > MAX_ASCII)` (an overlong sequence, which such a string
  can hold, ends the VM there) is gone. Proved with VeriFast
  (`prims/string_at.render`, LP64 and ILP32: every read inside the decoded
  string or slice for any bytes, the shift count, no overflow); mutants
  string-at-past-end (the fix reverted), string-at-end-check,
  string-at-sequence-length. Regression tests:
  tests/ctest/prim-string-at-test.cc (every lead byte 0xc0..0xff at the end
  of strings of 1 to 9 bytes, a cut slice and its concatenation, an
  external string; 580 failures without the fix) and
  tests/sandbox/cli/cut-slice-main.toit (`toit.run --untrusted`, compiled
  against a copy of the library without StringSlice_'s checks,
  run-cut-slice.cmake). An AddressSanitizer run was not made: the ASan
  host32 configuration does not link here (mbedtls objects need ubsan
  symbols). Upstream master: the same string_at; reachable by any program
  that brings its own StringSlice_ (or a snapshot with an invalid literal:
  upstream checks no literals). Observation, not changed (trusted only):
  `iterate_font_characters` (src/primitive_font.cc) decodes the same way;
  the font primitives are not in the untrusted set. string_rune_count and
  string_raw_at do not decode sequences.
* **concat_strings and string_add allowed a string one byte longer than
  the heap model's largest blob** (FIXED here, src/primitive_core.cc; an
  off-by-one in wave 7's fix of the wrapping sum, not on upstream master,
  which has no bound at all). MAX_CONCATENATION_LENGTH was 2^30 (2^62 on
  64-bit) and the checks let the sum reach it; the core's MAX_BLOB_LENGTH
  is exclusive (every byte length of its heap model is below it, so that
  it is a smi), and so is the C++ allocator contract's MAX_BLOB. The Rust
  ports decline a sum of exactly 2^30 by NeedsGc (the core's allocation
  entry refuses it), and the C++ then made the string, on a 32-bit VM with
  1 GB to spare: a string whose length is not a smi (`size` negative) and
  outside the heap model the Rust proofs rely on. Found by the VeriFast
  proof (`prims/strings.render`: allocate_string's `length <= MAX_BLOB`
  failed in string_add's helper). Now 2^30 - 1 (2^62 - 1). Reachable by
  untrusted programs in principle (a large literal and 64 references to
  it; the ESP32 has no 1 GB). Regression test
  tests/concat-strings-overflow-test.toit (host32: 64 references to a
  16 MB string throw OUT_OF_RANGE; before, the C++ allocated 1 GB). Mutants
  concat-strings-bound and string-add-bound.
* **concat_strings ignored byte_content's result** (FIXED here). A string
  slice that is not a slice of a string (its `from` above its `to`, or no
  heap object in its string field: a program's own StringSlice_ can be
  one, and the Rust port leaves such a slice to the C++) was concatenated
  as what the failed decoding left: the whole string it wraps, or nothing,
  copied by a memcpy from a null pointer (undefined even for 0 bytes).
  The decoding is checked now (WRONG_OBJECT_TYPE, as in string_add; the
  copy loop decodes again and the proof shows it gets the same lengths).
  Not a memory-safety bug: the partial result was a range of a live string.
  Regression test tests/ctest/prim-string-at-test.cc
  (test_concat_malformed). Mutant concat-strings-failed-part. Upstream
  master: the same code.
* **put_uint_big_endian accepted width 9, an off-by-one of the initial
  commit** (FIXED here, src/primitive_core.cc, and its Rust port,
  verified/core/src/prims/blob.rs `put_endian`, which mirrored it). Not a
  memory-safety bug: the bounds check used the same width, so the nine
  bytes were inside the destination. But the ninth byte was the sign byte
  of the arithmetic shift (`value >>= 8` on an int64: 255 for a negative
  value), where everything else accepts 1..8 (put_uint_little_endian
  rejects 9 and the readers too) and both Toit fallbacks of
  lib/io/byte-order.toit write `value >>> 64`, that is 0. So
  `BIG-ENDIAN.put-uint b 9 0 -1` wrote nine 255s while `LITTLE-ENDIAN`
  wrote eight 255s and a 0, and a 9-byte width is not a uint the library
  can mean (no int64 has a ninth byte; `ByteOrder.put-uint` documents no
  width above 8). The check is now `unsigned_width > 8`: width 9 fails with
  OUT_OF_BOUNDS and the fallback writes the 0, as in little endian. Width 0
  stays accepted (nothing written, as the fallback does). Reachable by
  untrusted programs (the port and the C++ for a literal destination); no
  effect on safety. Regression tests: tests/ctest/prim-byte-order-test.cc
  (width 9 now OUT_OF_BOUNDS for both writers) and
  tests/sandbox/cli/byte-order-width-main.toit (`toit.run --untrusted`:
  both byte orders, a fresh byte array through the port and a literal
  through the C++, give the same bytes; fails without the fix). The VeriFast
  proof (`prims/put_bytes.render`) is about the bounds and holds either way.
  Upstream master: the same `unsigned_width > 9`.

Wave 9 (the readers and writers behind the Rust ports, when the C++
behind a port runs, two audits):

* **read_int_big_endian, read_int_little_endian and
  put_uint_little_endian computed `width - 1` in int before checking the
  width: undefined behaviour for INT32_MIN, reachable by untrusted
  programs on 64-bit VMs** (FIXED here, src/primitive_core.cc). Wave 8
  observed it for the readers and called it unreachable for untrusted
  programs because "the Rust port rejects a negative width first"; it does
  not: every byte-array port decodes the byte array first and returns
  `NotPorted` for a copy-on-write destination not yet copied or an opaque
  byte array, leaving the width to the C++ (`blob.rs` `read_endian`,
  `put_endian`; "When the C++ behind a port runs"). So
  `LITTLE-ENDIAN.put-uint #[0, 0] -2147483648 0 0` (a byte-array literal is
  a CowByteArray_) runs the C++ with width INT32_MIN in an untrusted
  process; on ILP32 (the ESP32) an int argument is a smi and INT32_MIN is
  not one. In practice the compilers wrap and the width is rejected
  anyway; the fix makes it defined: the three check `unsigned_width == 0 ||
  unsigned_width > 8` on the unsigned width, as the unsigned readers do,
  and compute `width - 1` after the check. VeriFast proves all three
  (`prims/read_bytes.render`, `prims/put_bytes.render`); mutants
  read-int-width-overflow and put-uint-width-overflow put the old
  subtraction back and fail on LP64 (and verify on ILP32, where it cannot
  overflow). Regression test tests/ctest/prim-byte-order-test.cc: the six
  integer readers and writers called directly with every width from
  INT32_MIN to INT32_MAX that matters and every offset around a 10-byte
  array (results and bytes written; the undefined subtraction itself shows
  only under the proofs or a sanitizer). Upstream master: the same three
  primitives.
* put_float_32_little_endian and put_float_64_little_endian rejected the
  exact fit (`offset + 4 >= length`: an offset of length - 4 failed with
  OUT_OF_BOUNDS though the 4 bytes fit; the Rust port mirrored it). Not a
  safety issue: lib/io/byte-order.toit's fallback then wrote the bytes
  with put-int32 / put-int64. Fixed (branch fix/restart-hazards: `>` in
  both and in the port); tests/byte-order-test.toit calls the primitives
  directly at the end of the array.
  put_uint_big_endian accepts a width of 9 (the ninth byte is the sign
  byte of the arithmetic shift); the port mirrors it, and both are inside
  the bounds check (wave 10: an off-by-one, fixed, see above).
* The wave-8 count "behind the 106 ports, the C++ of 2 has a VeriFast body
  proof" was an undercount (8: array_new, the four integer divisions and
  string_write_to_byte_array were already proved); `metrics.sh` counts it
  now (17 after wave 9).
* Audit (ESBMC's `T()` value-initialization of aggregates, which ESBMC
  8.6 leaves nondeterministic): no harness under ../harness/ and no
  header under ../include/ value-initializes an aggregate with `T()`. The
  fourteen `T()` there are placement news of the intrusive list types
  and their elements (MessageFIFO, FinalizerNodeFifo, ObjectNotifierList,
  ProcessListFromProcessGroup, ProcessListFromScheduler and its
  ReadyLink, ProcessGroupList, SchedulerThreadList, TimerList) and of the
  harness's own Ec618EventSource: classes with user-provided constructors
  (LinkedListElement sets `next_` to null, LinkedFifo `tail_` to the
  anchor, DoubleLinkedListElement both links to itself), so value
  initialization calls the constructor, which sets every field. The
  harnesses' zeroing uses `T x = {}` and `T{}`. src/ was scanned too
  (`_new T()`, `= T()`, `return T()`): none. Harmless, nothing changed.
* Audit (system message types): neither an untrusted nor a trusted
  process can crash the VM or the system process with a system message on
  this branch. process_send on the system route (a negative pid) refuses
  TERMINATED and SPAWNED from every sender (wave 8); a trusted sender may
  send any other int type, a sandboxed one 2 (TRACE), 3, 4, 5, 7 and 64 or
  more (`PrimitivePolicy::may_send_type`). Without a boot process
  (Scheduler::terminate_process clears `boot_process_` before the boot
  process's destructor runs, with the scheduler unlocked, and the VM keeps
  running other processes until terminate_execution stops them) the
  default handling of send_system_message drops every type but TERMINATED
  (the `FATAL("unhandled system message")` of upstream was replaced by a
  drop on this branch, 6e064fc7); ESBMC `scheduler-delivery` checks every
  int type on both routes with no boot process, live or exiting. In the
  system process the container manager's `unreachable` (system/
  containers.toit) is behind the per-type handler map (it is registered
  for 0, 1 and 2 only), and MessageProcessor_.invoke-handler catches every
  exception of a handler and drops unregistered types with a warning.
  Upstream master still has the FATAL: any process that sends a system
  message other than TERMINATED or SPAWNED while there is no boot process
  ends the VM, e.g. a process printing an uncaught exception's trace
  (lib/system/trace.toit: `process-send_ -1 SYSTEM-TRACE_ ...`) while the
  boot process is being torn down. Not reproduced on upstream (no build of
  it here); for the lead's upstream list.

Wave 8 (the scheduler review's two findings, the error roots, the receive
path, weak maps):

* **A trusted process could forge the scheduler's TERMINATED (and
  SPAWNED) notices and end the VM with an exit code of its choice**
  (FIXED here, src/scheduler.cc, src/primitive_policy.cc). process_send
  with a negative pid routes a message to the system process
  (Scheduler::send_message_from, then send_system_message); sandboxed
  senders were stopped by `may_send_type`, trusted ones were not. The
  system process takes a TERMINATED notice as the termination of the
  sender (its gid and pid) with the payload as exit value; without a boot
  process the default handling makes the payload the VM's exit state. A
  trusted application container ending the VM with 42:
  `process-send_ -1 SYSTEM-TERMINATED_ 42` (toit.run exits with 42).
  Rule: the life-cycle notices originate only from the scheduler
  (Scheduler::new_process_message). send_message_from refuses both types
  from every sender on both routes (MESSAGE_PERMISSION_DENIED, the
  primitive throws PERMISSION_DENIED; the check comes after the encoding,
  so the existing tests that use type 0 to provoke an encoding error keep
  their error). Regression test
  tests/sandbox/trusted-forge-life-cycle-test.toit (exits 42 without the
  fix). ESBMC `scheduler-delivery` checks
  the refusal before any lookup or delivery, and the scheduler's own
  route (send_system_message with the termination decoding) separately.
  Upstream master: the same route, open to every process (there is no
  policy there).
* **Scheduler::spawn started a child whose SPAWNED notice the system
  process refused** (latent: unreachable today; now handled). The notice
  is refused only by the boot process's mailbox admission; the boot
  process has the system policy, whose quotas are all zero (no limit), the
  notice is charged one message and no bytes and is not restricted, so
  `mailbox_has_room` fails only at a counter of INTPTR_MAX messages, more
  than the address space can hold. Instead of relying on that, spawn now
  tears the child down before it ever ran (out of its group, destroyed
  outside the scheduler lock: its destructor frees the termination notice
  and the initial memory) and returns QUOTA_EXCEEDED_PROCESS_ID; the
  arguments are taken from the encoder only after the notice is queued,
  so a refused spawn transfers nothing. ESBMC `scheduler-spawn` (slow
  tier) checks both outcomes of the announcement: an accepted notice
  schedules the child with its arguments, a refused one destroys it with
  the arguments still in the encoder and the notice released once.
* **Map.weak lets an untrusted program observe the collector write into
  a reachable object** (a model gap, not a memory-safety bug; not
  changed). add_finalizer on a Map (allowed untrusted, CoreIndex::
  add_finalizer) registers a WeakMapFinalizerNode; at every old-space
  mark-sweep the marker skips the map's backing
  (MarkingVisitor::skip_marking) and WeakMapFinalizerNode::weak_processing
  writes the program's null into each value slot of the backing (or of a
  large array's arraylets) whose value is not otherwise reachable, and
  resets an unreachable weak map's size, spaces-left, index and backing.
  tests/sandbox/cli/weak-map-main.toit (`toit.run --untrusted`) observes a
  value become null. The writes are of valid references (null, smi 0)
  into in-bounds slots of objects the collector owns while the mutator is
  stopped; the core re-reads the heap after every collection (the epoch)
  and the verifier types stack slots, not the contents of arrays or
  instance fields, so neither memory safety nor the verifier's typing
  depends on it. But `gc_equiv` and the spec's GC step said a collection
  leaves every reachable object equivalent, which is false for weak maps.
  Refusing weak maps to untrusted programs is not a clean restriction:
  the SDK's ServiceResourceProxyManager_ (lib/system/services.toit) keeps
  every notifying resource proxy (network sockets, storage, discovery) in
  a Map.weak in the client process, so service resources would break.
  MODELED since stage 0 of the collector plan (branch gc/stage0-spec,
  verified/core/OBLIGATIONS.md "The collector"): a collection of the spec
  (verified/spec/src/v2/gc.rs) is weak processing (a map may be reset; a
  value slot of a map's backing array or arraylet that holds an object
  other than a tombstone may become null) followed by a compaction
  (garbage gone, live objects renumbered), and `gc_equiv(a, b)` means
  that b represents a state that collections reach from a's (the `stack`
  bridge, CONTRACTS.toml). `gc_equiv_trans`, `stack_copy_equiv` and
  `prim_retry` hold of that relation as stated, with no weak-map
  exception; which VeriFast proofs pass does not change (gc_equiv stays
  uninterpreted).
* **The error roots of a program image were not checked to be distinct**
  (a gap in the loader, now checked). The retry protocol decides by the
  root's address whether to collect and call a primitive again; an image
  with, say, WRONG_OBJECT_TYPE's root equal to ALLOCATION_FAILED's made a
  failure after a copy-on-write copy (string_write_to_byte_array, byte_zap,
  blit) a retried one. Compiled images have distinct roots; the format-2
  verifier did not check it. ProcessGroup::create now refuses such an
  image ("The retry obligation").
* (Wave 9: fixed, and reachable by untrusted programs after all, see
  wave 9 above.) Observation, not fixed (trusted programs only): read_int_big_endian and
  read_int_little_endian compute `width - 1` in `int`, which overflows
  (undefined) for width INT_MIN; the Rust port rejects a negative width
  before the C++ runs, so untrusted programs cannot reach it, and the
  unsigned result would be rejected anyway. Their proof needs a rule for
  Utils::wrapping_shift_left's variable shift count (not attempted).

Wave 7 (the retry obligation, the C++ behind the Rust primitives' declines,
the model gaps):

* **concat_strings summed the lengths of its parts without a bound: on
  32-bit an untrusted program overflows the VM's heap** (FIXED here,
  src/primitive_core.cc; ccde26f7). The primitive adds the lengths of the
  strings of an array in a `word`; 257 references to one 16 MB string sum
  to 2^32 + 16 MB, which wraps to 16 MB: a 16 MB string is allocated and
  the copy of all parts writes 4 GB past it (segfault on host32, heap
  corruption otherwise). Reachable by untrusted programs although the
  primitive is ported to Rust: the port declines sums above its
  MAX_BLOB_LENGTH (2^30 on 32-bit) and leaves them to the C++ primitive.
  On an ESP32 (128 KB untrusted heap) the parts can be a large string
  literal of the program (flash, not heap) and an array of a few thousand
  references to it. string_add (two parts) had the same unchecked sum
  (reachable only by trusted programs with a 1 GB string). Found by the
  retry audit, which followed every Rust decline to its C++ primitive.
  Fix: both check each part against what is left of the core's bound
  (MAX_CONCATENATION_LENGTH, 2^30 or 2^62) and fail with OUT_OF_RANGE.
  Reproducer and regression test: tests/concat-strings-overflow-test.toit
  (host32: segfaults without the fix, also `toit.run --untrusted`).
  Upstream master: the same concat_strings (sum unchecked), reachable by
  any program on a 32-bit VM.
* **The retry obligation holds for every C++ primitive of the untrusted
  set** (no violation): 62 cannot fail for want of memory, 88 fail only
  before any visible effect, 25 of them proved with VeriFast for every
  input, the others tested ("The retry obligation"). Close calls, all
  correct: timer.create takes the timer quota before its malloc and gives
  it back when the malloc fails; process_send neuters transferred byte
  arrays only after the message is allocated; register_monitor_notifier
  deletes the notifier when its message cannot be allocated; a failed
  decode leaves VM finalizer nodes for the GC that precedes the retry.
* **The core's allocation entry points let INTPTR_MAX through to
  Process::allocate_string's `length + 1`** (latent, wave 6). Fixed twice
  in parallel: the collector-proof work made Process::allocate_string
  reject INTPTR_MAX (ESBMC `process-blob-allocation`), and wave 7 made
  toit_v2_try_allocate_string and _byte_array return 0 above
  V2_MAX_BLOB_LENGTH (2^62 - 1 / 2^30 - 1, the heap models' bound;
  src/interpreter_v2.cc): the core's port then declines and the C++
  primitive allocates. Both checks are kept; the second gives the VeriFast
  contracts of allocator_string/_byte_array no length precondition, as the
  Verus ones (the "MISSING" clauses are gone). Mutants
  ffi-allocate-string-bound and ffi-allocate-string-unbounded. Branch-only code (not upstream).
* **Two model gaps closed by widening the model, not the C++**: blob
  lengths (MAX_BLOB) are now per width as the Verus heap model's (2^62 - 1
  on LP64, was 2^30 - 1 and then INT_MAX), and class ids below 2^31 on
  LP64 and every smi header on ILP32 (was 1024; CLASS_ID_BIT_SIZE = 10 is
  declared but unused, the C++ takes any class id). The encoder caps the
  class ids at 2^31 on LP64: `problematic_class_id_` is an `int` (a class
  id of 2^31 would truncate; it needs a 4 GB class table). Checked after
  the merge with the collector-proof base, whose newer proofs relied on the
  narrow model in three places, now generalized: HeapObject::class_tag and
  the finalizer flag lemmas read a header as 16 bits (now 64 bits, and the
  flag lemmas split a header's value into its five low bits over the rest,
  for any width), and byte_array_is_valid_string_content /
  byte_array_convert_to_string bounded `end - start` by the blob bound
  (now by the int range of `end`). No C++ change.
* No bug in the mailbox quota accounting (Process::_append_message and
  remove_first_message under the process mutex, the scheduler's lock
  around both; sizes and the restricted flag are set before the message is
  queued and never change; every queued system message is counted and
  uncounted once), nor in ExternalSystemMessageHandler::run (a failed
  decode deletes the whole message; an allocation failure keeps it for
  on_failed_allocation's retry).
* Latent, not changed (not a unit proved here): blob_index_of's SSE2 loop
  (x86_64 hosts only) counts with an `int` (`for (int i = from -
  last_bits; i < to; i += 16)`, `int answer`): a search past 2^31 bytes
  overflows the index (undefined behaviour; in practice a read before the
  blob). Byte arrays made by Toit code are below 2^31 bytes
  (byte_array_new takes an `int`) and a 2 GB string failed to allocate on
  the host (the process's memory limit), so not reproduced
  (repro/blob-index-of-large.toit). For upstream: `word i`, `word answer`
  (the same code there).
* Utils::is_valid_utf_8 agrees with a strict RFC 3629 validator on every
  sequence of 1 to 3 bytes and every 4-byte sequence starting 0xf0-0xf7, on
  both widths (the 64-bit and 32-bit state machines differ; 19.1 M
  sequences each; /home/flo/work/opentoit-sandbox-artifacts/annotated-cxx/
  repro/utf8-validator-exhaustive.toit).

Wave 6 (the external handlers' sender side, `sender/`):

* **MessageEncoder's one-argument constructor did not take its buffer: the
  external message handlers leaked it whenever the message could not be
  allocated** (FIXED here, src/messaging.h). The class says it takes
  ownership of the buffer and frees it in the destructor unless
  take_buffer() gave it to a message; ExternalSystemMessageHandler::send_
  (behind toit_msg_notify and ExternalSystemMessageHandler::send) and
  reply_rpc (toit_msg_request_reply) rely on it: when `_new SystemMessage`
  fails they return MESSAGE_OOM "since the destructor of the encoder
  already takes care of" the buffer. But `MessageEncoder(uint8* buffer)`
  left take_ownership_of_buffer_ at false, so each such failure leaked the
  encoded buffer (the data itself was handled right). Reachable from
  native services under memory pressure (the C API), not from Toit code.
  Found when the destructor's contract had to give the buffer back in
  send_'s out-of-memory path. Fix: the constructor sets the flag (its
  other users, Process::set_main_arguments and set_spawn_arguments, always
  call take_buffer). Reproducer and regression test:
  tests/ctest/message-encoder-ownership-test.cc (a 1 MB buffer, mallinfo2:
  fails without the fix). Mutant sender-encoder-owns-buffer. Upstream
  master: the same constructor and the same two callers.
* No other ownership bug on the external handlers' sender side: the data
  is freed exactly when free_on_failure says so, the buffer exactly once.
  RPC reply ids must be non-negative (write_cardinal of an int as a uword):
  the Toit side wraps its ids below 2^30 (lib/rpc/rpc.toit).

Wave 6 (the Rust/C++ boundary, `ffi/`):

* **The trusted GC contract of waves 1-5 was false: it said the stack's
  used slots were byte for byte the same after a collection** (FIXED in
  the model; no C++ change). v2_gc's contract (grow_stack's, wave 1)
  ensured `same_abstraction`, i.e. `drop(top * W, bs2) == drop(top * W,
  bs)`: a moving GC rewrites every reference slot to the moved object, so
  the claim was false whenever a slot held a moved object, and the proof of
  stack growth rested on it. It now says what the GC does: the VM state
  after it (stack, heap, epoch) is `gc_equiv` to the one before (an
  uninterpreted relation the `stack` and `heap` bridges interpret: since
  stage 0 of the collector plan, the state after is one that collections
  of the spec reach from the state before, `toit_spec::v2::gc::gc_steps`;
  before, the same abstract state), and stack growth, the allocations and the primitive
  call are proved over that, with `stack_copy_equiv` (the old `stack`
  bridge, now a named assumption) for the copied stack.
* **An assumption of the Verus side the C++ wrapper does not establish:
  the retry of a primitive after an out-of-memory failure completes the
  original step** (`prim_retry`, CONTRACTS.toml). gc_call_primitive says
  the whole C++ call is a completion of the PRIMITIVE step; the C++ calls
  the primitive up to four times, each time on the state the failed call
  left (after a GC). That is a completion of the original step only if a
  call that fails for want of memory changes nothing the spec sees: a
  property of every primitive (allocate before changing anything), not of
  the wrapper, and stated nowhere before (TRUSTED.md section 8 lists
  prim_default only). Reviewed for the untrusted set's C++ primitives
  (process_send neuters transferred byte arrays only after the message is
  allocated; the receive primitives give the blocks back on an allocation
  failure, wave 5); not checked for the others. (Wave 7: checked for all 150, "The retry obligation".)
* **The epoch the core relies on is sound only because the retry loops are
  bounded** (verified; no bug). The core keeps its stack view when the
  epoch word is unchanged (TRUSTED.md, Epoch). The word wraps; the proof
  shows at most three v2_gc calls per allocation, stack growth or
  primitive call (two collections; the third only reports the failure)
  and at most four calls of the primitive, so an unchanged word is an
  unchanged count (`toit_v2_allocate_exception`, not rendered and without
  an epoch clause, makes two allocations, so up to four collections). The
  mutants ffi-*-retries take a bound out: the proof fails.
* The string allocator now rejects `INTPTR_MAX` before adding its terminator.
  The native `process-blob-allocation` check covers both FFI entries and the
  process allocators across the full input word. The `byte-array-initialization`
  check follows each byte-array constructor to the libc fill and checks its
  destination, extent, and value for internal and external storage.
* The VeriFast model is narrower than the C++ in three places, listed as
  gaps in CONTRACTS.toml: class ids below 1024 (`header_ok`), blob lengths through 2^30 − 1 on ILP32 and INT_MAX on LP64
  (the allocation precondition; TRUSTED.md allows lengths below 2^62 on LP64), and incomplete allocator payload contracts (a new instance's null
  fields, a double's bits, a byte array's zeros are the allocator's, not
  stated). The exception wrapper still converts its value from a word to a
  pointer. The no-GC array wrapper takes the tagged filler as a pointer;
  Rust reconstructs it with exposed provenance at the trusted heap boundary.
  Its caller proves the filler is encodable and denotes a smi or live object.
  The wrapper checks the length and passes the filler through. Given writable
  storage for a fresh array, the initializer sets the length and fills every
  slot. The allocator contract still supplies the storage, sets the class,
  and connects the initialized object to the heap model.
  (Wave 7: the class-id and blob bounds closed, "Findings, Wave 7"; the
  payload words and the provenance stay, "Not attempted".)
* The model's large-integer allocator no longer requires a value outside
  the smi range (the C++ takes any value, and the Rust allocator's
  contract has no such precondition); decode_integer's postcondition
  keeps the decoder canonical (mutant decoder-integer-canonical).
* Build: test snapshots did not depend on the compiler (f3f44dde: they do
  now, through the toit.compile target).

Wave 5:

* **Double free of a message's out-of-line data when a receiver dies
  after a failed decode** (FIXED here, src/heap_roots.h; 05159afd).
  Reachable by any process, sandboxed included, against the VM's malloc
  heap. A failed decode gives the blocks back to the message by clearing
  the finalizer bits of the external strings and byte arrays it made
  (remove_disposing_finalizers); their VM finalizer nodes stay until the
  next GC, which unlinks them. VmFinalizerNode::heap_dying freed the
  memory of every node without looking at the bit. So a process that
  fails to decode a message twice (an allocation failure, and again on
  the retry after the GC: task_receive_message throws) and then ends
  (uncaught exception: no GC in between) frees each such block twice: the
  message frees it when the process deletes its mailbox, the dying heap
  again. A receiver controls both its heap limit (set-max-heap-size) and
  its end, and any sender can make the message (a byte array over 128
  bytes, then lists). glibc aborts the VM ("free(): double free detected
  in tcache 2"); without its check, heap corruption. The same with
  main_arguments and spawn_arguments. Found while writing the contract of
  clear_has_active_finalizer ("gives the block back") for the receive
  proof: the GC side did not honour it at heap death. Fix: heap_dying, like
  weak_processing, frees only when the bit is set. Reproducers and
  regression tests: tests/message-receive-oom-test-compiler.toit (end to
  end from Toit code: aborts without the fix) and
  tests/ctest/message-receive-ownership-test.cc (through main_arguments,
  also host32). Upstream master: the same heap_dying and the same callers.
* **The malformed-message leak of wave 3: fixed and proved** (05159afd;
  the wave-4 draft applied). task_receive_message, main_arguments and
  spawn_arguments drop a message the decoder rejects (after giving the
  blocks back) and free all of it; before, it was delivered as decoded
  and the blocks after the error leaked. Unreachable from this branch's
  encoder (b609da9f), reproduced with a hand-made message
  (message-receive-ownership-test.cc: 1 MB leaked without the fix). The
  drop alone would have introduced the double free above (the dropped
  message frees the blocks the decoded objects' nodes still name): both
  are needed. Upstream master: delivers malformed messages as decoded.
* **encode_error read a proxy byte array as bytes** (FIXED here,
  src/encoder_visitor.h EncodeVisitor::visit_byte_array; reported by the
  coordinator from the core fuzzer on the assertion-enabled sanitizer
  build: `objects.h:591 external_tag() == RawByteTag || ...` 3 times).
  The exception and trace encoder (encode_error: any object as the error's
  message, and the stack) built ByteArray::Bytes over any byte array; for a
  proxy (an external byte array whose address is a C++ struct: a timer, a
  resource group, tagged with the struct's type) that calls as_external,
  whose assertion forbids it. The code is wrong, not the assertion: it
  treats a struct pointer as bytes. Release builds read the proxy's
  external length, 0 for every proxy the VM makes, so nothing was read
  (no memory-safety impact in release; assertion builds stopped). Fix: a
  non-raw external byte array is encoded as empty. Regression test:
  tests/encode-error-proxy-test.toit (stops the asan build without the
  fix). The byte-array writer now has a native
  ESBMC proof for both word widths. The message encoder uses the separately
  proved byte_content, which refuses proxies.
* No other bug in the receive path: on every path (no message, a monitor
  notification, a finalizer to run, the result array not allocated, an
  allocation failure, a malformed message, success) the message's buffer
  and blocks are freed exactly once (or kept whole for the retry), and
  the walk of MessageDecoder::deallocate frees every block once (under
  the IPC assumptions; since branch ipc/prove-assumptions deallocate frees
  the table's blocks, no walk and no assumption).

Wave 4:

* **TISON integers were not portable between 64 and 32 bits** (wave 3's
  finding 3, FIXED here, src/messaging.cc; 1d19379a). A 64-bit VM writes
  smi tags up to 2^62, which a 32-bit VM rejected above 2^30
  (WRONG_OBJECT_TYPE: a millisecond timestamp in an asset), and a 32-bit
  VM writes large integers that a 64-bit VM decoded as non-canonical large
  integers in its smi range (equal, not identical, encoded again as large
  integers). Fix: the smi tags' magnitude is read with 64 bits on both
  widths (read_cardinal_64; read_cardinal checks that a length fits the
  word) and decode_integer makes every integer canonical: a smi whenever
  the value is in this VM's smi range, else a large integer (int.MIN only
  with the large-integer tag). Proof: decode_integer's postcondition (a
  smi for a value in the smi range; until wave 6 also the allocator's
  `canonical` clause), mutant decoder-integer-canonical. Tests:
  tests/tison-integer-width-test.toit (host and host32: fails without the
  fix on both), tests/tison-test.toit updated (2^62 with a smi tag is now
  an integer). Upstream master: the same decoder (smi tags read as words,
  large integers allocated as they are).
* **decode_process_message decoded any message without a process** (wave
  3's finding 4, made SAFE here; 1d19379a). Not provably unreachable (any
  unrestricted process can send a TERMINATED system message with any
  content; the window, no boot process, is empty in practice), so it now
  reads only an integer in the range of `int` and refuses everything else
  before decoding it. Reproducer and regression test:
  tests/ctest/message-process-message-test.cc (crashes without the fix:
  null, strings, arrays and large integers dereferenced the missing process
  or program). Upstream master: the same code (`decoder.decode()` with a
  null process, "TODO(kasper): Make this more robust").
* **time_info: signed overflow near INT64_MIN** (red-team round 4, FIXED
  and PROVED here, src/primitive_core.cc utc_fields). The seconds of the
  day were `timestamp - days * SECONDS_PER_DAY` with `days` rounded down:
  for the timestamps of the last partial day above INT64_MIN the product is
  below INT64_MIN (undefined behaviour, UBSan flags it; release builds
  wrapped and then threw OUT_OF_RANGE for the year). Reachable by an
  untrusted program calling the primitive directly. Fix: floor_mod. The
  primitive and its whole calendar are now proved free of overflow and
  lossy conversion for every int64 on both widths (`prims/time_info`); the
  proof found no other overflow (local_fields' year check is what keeps its
  shift in range: mutant time-info-local-year). Regression test:
  tests/time-info-range-test.toit (the window's timestamps; meaningful
  under UBSan, the proof is the guard in release builds). Upstream master:
  not affected (utc_fields is this branch's, 431ceaf8; upstream's time_info
  calls gmtime_r/localtime_r and returns uninitialized fields when they fail,
  fixed here by 637498d3). If 431ceaf8 goes upstream, the fix goes with it.
* **decode_external_data: the inline length was unchecked** (hardened here,
  src/messaging.cc; latent). The external message handlers' decoder read
  the length of inline byte arrays and strings into an `int` without a
  check: a cardinal above INT_MAX became a negative int, `malloc(max(1,
  n))` one byte and `memcpy(copy, ..., n)` a copy of almost SIZE_MAX bytes
  (heap overflow), and a length of INT_MAX overflowed `encoded_length + 1`
  (undefined behaviour). Unreachable from the encoder (it writes inline
  only small contents; the proof's `ipc_room` assumption covered it), so not
  a reachable bug; the check (`length < 0 || length > remaining()`, as in
  decode_byte_array) makes the proof independent of the assumption for
  these two values. Mutants decoder-external-inline-length and
  -string-length. Also: an RPC request's id and name are cardinals
  converted to `int` (modular: an id above INT_MAX is truncated; the reply
  goes to the truncated id; functional only). Upstream master: the same
  code.

Wave 3 (the decoder):

* **The encoders sent arrays the receiver cannot decode, and the receiver
  then leaked the message's out-of-line data** (FIXED here, src/messaging.cc
  encode_array, encode_map; b609da9f). An array of a program heap can be
  longer than a process heap holds (format-2 images bound an array only by
  the image; the format-1 snapshot reader by the program heap's blocks,
  4092 against 4082 elements on 64-bit, 1020 against 998 on 32-bit). The
  IPC decoder rejects such an array (`length > max_length_in_process()`)
  as malformed, and task_receive_message (likewise main_arguments,
  spawn_arguments) only distinguishes allocation failures: a malformed
  message is delivered as decoded, its value 0 (the decoder's null is the
  smi 0), and free_data_but_keep_externals frees the buffer but not the
  out-of-line blocks after the array (malloced copies, transferred
  external byte arrays: up to 8 per message, within the sender's message
  quota). So a crafted sandboxed program could make the system process
  leak memory with every message. Fix: the encoders refuse an array (list,
  slice) longer than `Array::max_length_in_process()` and a map of more
  than half that, so everything they produce decodes (which the decoder's
  IPC assumption needs). Reproducer: tests/ctest/message-oversized-array-
  test.cc (an over-long array built outside the heap; fails without the
  fix). Not reproduced end to end: making such a literal needs an image
  editor that grows program-heap blocks (tools/heapcraft.toit keeps block
  counts). Upstream master: the same encoder, the same decoder check and
  the same primitive (reachable there only with a crafted snapshot, as
  upstream runs no untrusted programs). The primitive's treatment of a
  malformed message stays (now unreachable from the encoder): a draft below.
* **read_cardinal dropped the bits of a digit beyond the word** (FIXED
  here, src/messaging.cc; 965bff66). #3362 bounded the number of digits
  (shift < WORD_BIT_SIZE) but not their bits: the last digit at shift 63
  (28 on 32-bit) was shifted out, so the TISON cardinal 2^64 + 5 decoded
  as 5 and 2^64 as an array length of 0 (silently, as a valid message).
  VeriFast refuses the unsigned overflow of `digit << shift`; the fix
  checks `digit > (UINTPTR_MAX >> shift)` (malformed), and the proof shows
  the sum then stays in the word (`radix.c`). Not memory-unsafe (every
  length is checked afterwards) but a second encoding of every value.
  Regression test: tests/tison-cardinal-overflow-test.toit (both widths).
  Upstream master: worse, no bound at all (`result += ... << shift` with a
  shift up to the input's length: undefined behaviour), as before #3362.
* **TISON smis are not portable from 64 to 32 bits** (FIXED in wave 4, above; a
  functional bug, not a memory-safety one). The encoder writes every smi
  as TAG_POSITIVE_SMI/TAG_NEGATIVE_SMI; on a 64-bit VM that is any value
  below 2^62. A 32-bit VM rejects one above its smi range (2^30) as
  malformed, and read_cardinal cannot even read one above 2^32. So TISON
  made on a 64-bit host (assets of host tools) with an integer such as a
  millisecond timestamp (1.7 * 10^12) fails to decode on an ESP32 with
  WRONG_OBJECT_TYPE. Fix proposal: decode an out-of-range smi tag as a
  large integer (a 64-bit cardinal reader for the two smi tags), or encode
  values outside the 32-bit smi range as TAG_LARGE_INTEGER. Upstream
  master has it too (with the undefined shift).
* **TISON large integers in the smi range are not canonical** (FIXED in wave 4, above;
  minor). TAG_LARGE_INTEGER with the value 5 decodes to a LargeInteger 5:
  `==`, hashing and maps treat it as 5, `identical x 5` is false (reproducer
  /home/flo/work/opentoit-sandbox-artifacts/annotated-cxx/repro/tison-large-
  integer-small.toit). The encoder never writes one; a fix would return a
  smi when the value fits.
* **MessageDecoder::decode_process_message decodes without a process**
  (latent; made safe in wave 4, above). The scheduler decodes a TERMINATED system message
  itself when there is no boot process, with `MessageDecoder(null,
  buffer)`: for anything but a smi the decoder dereferences the missing
  process or program (the proof's contracts require both). Any
  unrestricted process can send TERMINATED to -1 with any content, but the
  window is empty in practice: when the boot process terminates, its own
  TERMINATED message makes the scheduler terminate the VM (tried: a child
  outliving the boot program never runs again). Fix proposal (draft): check
  the first byte for a smi tag before decoding.
* No other bug in the decoder: every TISON read is bounded, every length
  is checked before the copy or allocation of that size, the half-built
  map's fields are null so a failure leaves the heap well-formed, the
  externals table is bounded (FATAL beyond 8, as the encoder reserves at
  most 8).

Waves 1-2:

* **The Verus contract of `gc_grow_stack` lacked a bound on `needed`**
  (found by both pilots; FIXED by `core/trusted-integration`, merged).
  Without a bound the C++ overflowed at `static_cast<word>(needed)` and at
  `(length - free) + needed`. Now the C++ returns STACK_OVERFLOW for
  `needed > Stack::max_length()` and verifies without any precondition on
  `needed`; the Verus contract requires `needed < GROW_STACK_MAX_NEEDED`
  (CONTRACTS.toml: a Verus-only clause, sound because the C++ precondition
  is weaker). The mutants `grow-stack-unbounded`, `grow-stack-word-range`
  take the new check out again and fail at the cast and at the sum.
* **The encoders' size limit was dead on 32-bit: heap overflow in
  `tison.encode` on the ESP32** (FIXED here, src/messaging.h and
  messaging.cc). a4d19ec2 stopped the encoders at
  `cursor_ > MESSAGING_ENCODING_MAX_SIZE` (0x7fffffff), which a 32-bit
  `word` can never exceed: the size pass of a shared object graph
  overflowed the cursor (signed overflow; it wraps), returned a small
  size, and the write pass wrote gigabytes past the byte array allocated
  for it. Reproduced on the host32 build with 100 x 100 x 43 references to
  one 10 KB string (segfault; the 64-bit VM throws OUT_OF_RANGE), and
  reachable by untrusted code with a few KB of memory (`tison.encode`;
  `process_send` and `spawn` of unrestricted senders too). The external
  byte counter could overflow the same way (8 out-of-line copies of one
  blob). Fix: the limit is 0x3fffffff and covers the out-of-line data
  (`is_too_large` checks `total_size()`), and `encode_copy` and
  `encode_byte_array` check a blob's length against what is left before
  adding it, so `cursor_ + external_bytes_` stays below the limit plus the
  few bytes written between two checks (`ENC_SLACK`). The VeriFast proof of
  the encoder needs exactly this (mutant `encoder-size-limit`). Full ctest
  green; tests/message-encoding-size-test.toit passes on both widths.
* **The out-of-line copy of a string read one byte past its content**
  (FIXED here, src/messaging.cc encode_copy). It copied `length + 1`
  bytes from the content byte_content returned, for the terminator. A
  string slice's content is not followed by a '\0' (the receiver's
  allocate_external_string repaired that), and byte_content with
  STRINGS_OR_BYTE_ARRAYS lets a crafted string slice wrap a byte array:
  for an external byte array (its own malloc block of exactly `length`
  bytes) ending at the slice's end, the copy read one byte past the block.
  Fix: copy `length` bytes and write the '\0'. The mutant
  `encoder-copy-terminator` reverts it (memcpy's precondition fails).
  Also made `TISON_VERSION` a `static const` (it was a mutable static
  global, never written).
* No bug or missing check in the newly covered code: the real
  `encode_any` (including the byte-array/string class branches, the double
  and large-integer reads and the printf of an unencodable class tag), the
  write barrier added to `toit_v2_grow_stack`, the ARGS expansion of the
  primitive, and the NestingTracker verify as they are.
* The pilot's hand copy of the encoder had the message tags off by one
  (`TAG_POSITIVE_SMI` is 1); the constant table, checked against the C++,
  has the real ones. Hand renderings do drift; generated ones cannot.
* **byte_content / mutable_byte_content: no bug** in the decoding of
  attacker-controlled slices and copy-on-write byte arrays (bounds, depth,
  the external tag, the program heap; a source range stays valid when the
  destination's copy-on-write replaces a backing in the same primitive).
  One dead check: `if (content == null) return inner_success;` in the
  slice branch of `mutable_byte_content` compares the out-parameter
  (the address of a local of the wrapper, never null) instead of
  `*content`; VeriFast proves it dead (run with `-allow_dead_code`). It
  has no effect; were it live, it would return the whole backing instead
  of the slice, still inside one writable byte array. Not changed (no
  behaviour difference); a cleanup for upstream.
* VeriFast 26.10's Rust front end does not support `>>` ("Todo:
  BinOp::Shr"): six external_body bodies of view.rs use it.

## Upstream candidates

Drafts, not filed (no issue or PR has been opened).

* Branch proofs/primitive-leftovers: upstream's `seconds_since_epoch_local`
  (src/primitive_core.cc) detects a failed mktime by errno; ESP-IDF's
  newlib does not set it (a year outside [-8100, 11900]), so the ESP32
  returns -1 instead of null. Fix: the weekday sentinel (set tm_wday to
  -1, failure is -1 with the weekday unchanged), as on Linux here.
  "Findings".

* Wave 11: upstream's snapshot reader copies an object's header word
  (src/snapshot.cc `read_object`), finalizer flag included, and
  `MessageEncoder::encode_byte_array` transfers an external byte array
  with the flag: a crafted snapshot's large byte-array literal sent in a
  message would be freed by the receiver. Upstream runs trusted
  snapshots only; a check in the reader (refuse the flag) would close it.
  blob_index_of's SSE loop indexes with an `int` (blobs above 2 GB on
  x86-64 hosts). "Findings", wave 11.

* Wave 7: `concat_strings` (src/primitive_core.cc, upstream
  primitive_core.cc:1767) must bound the sum of its parts' lengths (on a
  32-bit VM the sum wraps and the copy overflows the result: "Findings");
  the same for string_add's helper (`len_a + len_b`). The fix of ccde26f7
  (OUT_OF_RANGE above 2^30 / 2^62) and tests/concat-strings-overflow-test.toit
  go with it.

* Wave 6: `explicit MessageEncoder(uint8* buffer)` (src/messaging.h,
  upstream messaging.h:168) must take ownership of the buffer
  (`take_ownership_of_buffer_(true)`): ExternalSystemMessageHandler::send_
  and reply_rpc leak the encoded buffer when allocating the SystemMessage
  fails ("Findings"). One line; tests/ctest/message-encoder-ownership-test.cc
  goes with it.

* Wave 5: VmFinalizerNode::heap_dying must not free the memory of an
  object whose finalizer bit is clear (src/heap_roots.h, upstream
  heap_roots.h:94): the double free of "Findings", reachable upstream by
  any process that fails to decode a message twice and then ends. One
  line; the regression tests of 05159afd go with it. With it, the drop of
  malformed messages (task_receive_message, main_arguments,
  spawn_arguments: 05159afd) can go too.

* `mutable_byte_content` (src/objects_runtime.cc, the byte-array slice
  branch; upstream master has the same line, objects_runtime.cc:80):
  `if (content == null) return inner_success;` tests the out-parameter,
  which is never null, so the check is dead (VeriFast proves it, see
  "Findings"). The comment means `*content`: an inner success with a null
  content (a failed allocation does not give one: it returns false with
  the error set; a neutered external byte array does, address null and
  length 0). But `if (*content == null) return inner_success;` would
  return the whole (empty) backing for ANY slice bounds of a neutered
  array, where today bounds other than [0, 0] fail. Proposed one-line fix:
  delete the line (behaviour unchanged, as it is dead); the `*content`
  variant is safe (length 0) but accepts bogus bounds.
* The encoders' sizes on 32-bit: upstream master still returns the size
  as `unsigned` (messaging.h:175) and has no size limit, so the
  truncation of a4d19ec2 applies there on every width; the fix of this
  branch (a limit of 0x3fffffff including out-of-line data, blobs checked
  against what is left) is the one to propose, together with a4d19ec2.
* encode_copy's `memcpy(data, source, length + extra)` (upstream
  messaging.cc:461): the one-byte over-read for a string slice over a
  byte array ("Findings"); the fix is two lines.
* VeriFast (drafts for its issue tracker): the C++ front end rejects every
  pointer cast ("The other route" above); ghost code cannot take the
  address of a parameter before the real code does ("Taking the address
  of this expression is not supported"), so a conversion of a parameter's
  chunk before its first `&` in the code is impossible; the prelude has no
  `u_llong_integer`-to-`chars` auto lemma (model/llong.gh adds it);
  `lemma_auto` with a body is a parse error in a .c file (fine in a .gh).
  Wave 3: with the default prover (Redux) `is_smi_w(0)` (a fixpoint
  `w % 2 == 0`) is not provable, with Z3 it is (the decoder runs with
  Z3); a truncating cast has no known value even in range
  (`/*@truncating@*/(word)u` with `u <= INTPTR_MAX` is not known to be
  `u`; `truncate_signed_def` with a Z gives single values, e.g. 0); the
  elements of a `uchars` chunk are not known to be bytes (a lemma per
  read, `uchars_nth_limits`).

Wave 3 (the decoder; upstream master's messaging.cc has all of them):

* The encoders' arrays and maps longer than a process heap holds
  (b609da9f): the two checks in encode_array and encode_map ("Findings");
  upstream reaches it only with a crafted snapshot. With them, the
  task_receive_message/main_arguments/spawn_arguments handling of a
  malformed message (delivered as decoded, the externals after the error
  leaked) is unreachable; a defensive fix would drop such a message with
  `remove_disposing_finalizers()` and the message's own deallocation.
  Wave 4 draft (applied and proved in wave 5, 05159afd, together with
  the heap_dying fix it needs): in task_receive_message, after the
  allocation-failure branch, `if (decoder.malformed_input()) {
  decoder.remove_disposing_finalizers(); process->remove_first_message();
  return process->null_object(); }` (the library skips a null message);
  in main_arguments and spawn_arguments the same with
  `clear_main_arguments()` / `clear_spawn_arguments()`,
  `MessageDecoder::deallocate(arguments)` and `FAIL(INVALID_ARGUMENT)`.
* decode_external_data's inline lengths (wave 4, "Findings"): the two
  checks.
* read_cardinal (965bff66 here): upstream shifts by any amount (undefined
  behaviour for long cardinals) and drops high bits; #3362's digit count
  check plus this branch's digit check.
* TISON smis between 2^30 and 2^62 written on 64-bit fail to decode on
  32-bit (and 32-bit large integers in the 64-bit smi range decode as
  non-canonical large integers on 64-bit): fixed in wave 4 (1d19379a:
  read_cardinal_64, decode_integer, and the tests); the fix to propose.
* decode_process_message without a process: fixed in wave 4 (1d19379a:
  reads only an int-sized integer; tests/ctest/message-process-message-
  test.cc); upstream has the same code and the same TODO.

## One contract, two renderings

verified/CONTRACTS.toml writes each leaf contract (gc_grow_stack,
gc_allocate_instance, gc_allocate_double, gc_allocate_exception,
gc_call_primitive) once, clause by clause: name, Verus text, VeriFast
text, bridge, note. verified/tools/contract_check.toit (in check.sh)
compares the clauses with the Verus external_body function and the
conjuncts with the contract of the generated rendering; a change on either
side fails until the table, and the other side, follow. "MISSING" marks a
clause one side lacks and is reported. The bridges between the views,
`stack` (the machine's reloaded views against the VM state `vm(p, v, n)`
and `vm_equiv`), `heap` (the abstract heap against VeriFast's
`heap(objs, H)` at `(uword)o - 1`) and `primitive` (a primitive's
`prim_out` against the spec's `prim_call_post`), are written there once:
**the remaining reviewed assumption** of the seam, with the three
named lemmas of `ffi/` (gc_equiv_trans, stack_copy_equiv, prim_retry).
Since wave 6 both sides are checked for every leaf contract the verified
loop uses except gc_allocate_exception (gc_grow_stack, gc_allocate_instance,
gc_allocate_double, gc_call_primitive) and for the Rust primitives'
allocator (allocator_large_integer, _double, _array, _string, _byte_array). A clause whose Verus text is
empty is a VeriFast conjunct the Verus side states by a type (the views of
a `&mut Heap`). Contracts between two pieces of C++ (the allocator's,
Array::at_put, used by the decoder) are in the table too, with no Verus
function: only the VeriFast prototype (model/objects.gen.h) is compared.
contract_check also requires every bodiless lemma of a rendering and, since
wave 6, of a ghost header (`.gh`) to be a listed assumption.

## One layout table

verified/LAYOUT.toml lists the layout facts both heap models rely on, once,
per object kind (tagging, header bits, class tags, instance, task, array,
double, large integer, byte array internal/external with the RawByteTag,
string internal/external with the sentinel and half words): value on
64-bit and on 32-bit, the C++ expression, the Verus constant of
verified/core/src/layout.rs and the VeriFast macro of `model/constants.h`.
verified/tools/layout_table.toit (in check.sh) compares every Verus name
with layout.rs on both widths and generates
`model/layout.gen.constants.cc`, static assertions of every C++ expression
and every VeriFast macro against the table, compiled for x86_64 and i686 by
`constants-check.sh` (74 checks). The model's predicates use the
`LAYOUT_*` macros (word indices of the length, element, external address
and tag words, byte offsets of the half words and of the content), so a
fact changed on either side fails until the table and the other side
follow. The later Verus raw-pointer work can import the same rows (the
names are layout.rs's).

## The Rust raw-memory layer

Trusted items of crate core (verified/TRUSTED.toml, `rust/census.sh`): 93
external_body, 66 unsafe (159), of which 58 are view.rs accessor bodies (27
with integer-to-pointer casts, 6 with `>>`) and 19 the FFI wrappers of
ffi.rs (15 call C++: contracts, not bodies).

Like for like, on the same five accessors (class_id, class_tag, field,
array_length, element):

| | VeriFast (Rust front end) | Verus with vstd::raw_ptr |
|---|---|---|
| bodies | verbatim (copy-out is textual: the sidecar mechanism without a translation) | rewritten: no integer-to-pointer cast in Verus; `with_exposed_provenance` + `ptr_ref` |
| result | 3 of 5 (class_id, class_tag: `>>` unsupported) | 5 of 5, 11 obligations, < 1 s |
| annotations | 3 predicates + 2-6 ghost lines per accessor | a permission map per object + one assert per accessor; callers must thread `Tracked` permissions |
| what stays trusted | VeriFast, the copy (tool-checked), the bridge from words to the abstract heap (`heap`) | vstd's raw_ptr axioms, and an external_body that hands out fresh permissions after every GC point (the same bridge, but stated in Verus) |

Verdict: VeriFast is cheaper now (no change to verified/core, bodies
verbatim; with the shift supported about 90% of the view.rs bodies would
go through as they are). Verus with permissions leaves less trusted in the
end: the accessors' abstract meaning (`r == objs()[id].class_id`) becomes
provable inside the one proof, and the trusted part shrinks to the
permission hand-out at the FFI returns. But it changes every accessor and
its callers (a `Tracked` heap-permission invariant through the machine),
an estimated 3-4 weeks against 1 week for VeriFast on all view.rs bodies.
Recommended: VeriFast now for the bodies (automating the copy-out with the
sidecar check), Verus permissions as the long-term step when the heap
model is revised.

## The device configuration

The renderings are made from Clang's AST of the host build (`env.sh`,
`vm_cxx_flags`: LP64 and i686), so what VeriFast proves is the host's
preprocessed text with the host's constants. `device-check.sh`
(`verified/check.sh` section `cxx-device`, about 2 minutes) compares that
with what the firmware compiles, for the ESP32, ESP32-C6 and ESP32-S3
configurations of `verified/tools/device_config.sh` (an ESP-IDF build of
the firmware with the verified core, format 2 and sandboxes, configured
but not built: the device GCC, every define and include path of the
toit_vm component, the generated sdkconfig.h), in three ways:

* **Tokens.** For every `@render` (651 sections, 571 distinct
  definitions; the translator's self-test under `tests/` excluded), the
  sidecar's copy locates the definition's lines in its source file (the
  drift check makes the copy the source's tokens); the function's
  translation unit is preprocessed with the host 32-bit flags and with each
  device's compile command, and the tokens of those lines are compared
  (`verified/tools/device_render_check.toit`). Two differences that do not
  change the meaning are normalized first: section attributes (IRAM
  placement) are dropped, and integer literals are compared by value and
  type class on a 32-bit target (glibc writes `INT_MAX` as `2147483647`,
  newlib as `0x7fffffff`; newlib's `INTPTR_MAX` is a `long`).
* **Constants.** The renderings' constant checks (`*.gen.constants.cc`,
  `*.abi.cc`), compiled for x86_64 and i686 by `constants-check.sh`, are
  compiled with each device's compile command; a failed assertion is a
  constant the proof used with the host's value.
* **ABI facts.** `abi-probe.cc`, compiled (not run) for the host and each
  device: sizes, alignments, signedness and the C types of the typedefs,
  read from symbol sizes.

Every difference is listed in `device-differences.toml` with its digest
and a reason; an unlisted difference fails, and so does a listed one that is
gone or has changed. The self-test plants a conditional on TOIT_FREERTOS
in `FreeList::add_region` (copies of src/ and of the sidecar) and a
macro that the device defines otherwise (USE, in top.h), and adds a stale
entry: each must be reported.

Result (2026-11-28, all three chips alike, 1938 function/target pairs
compared):

| Function (sidecar) | Device difference | Status |
|---|---|---|
| `v2_validate` (ffi/interpreter_v2) | `#ifdef TOIT_FREERTOS`: the device compiles an empty definition | host debugging aid; the device's empty body is not rendered |
| ~~`primitive_seconds_since_epoch_local` (prims/local_epoch)~~ | ~~`#ifdef TOIT_LINUX`: mktime failure by errno on the device, by the tm_wday sentinel on the host~~ | **gone** (branch proofs/primitive-leftovers): the errno test was a bug on the device (newlib does not set errno, "Findings"); the device uses the sentinel, the same tokens as the host |
| `OS::get_platform`, `OS::get_architecture` (prims/platform) | host OS layer (os_linux.cc, os_posix.cc); the device's are in os_esp32.cc | **the device's proved too** (branch proofs/primitive-leftovers): `prims/platform_esp32.render`, `platform_esp32c6.render`, `platform_esp32s3.render` (`@device` sidecars, below) render os_esp32.cc's definitions and the two primitives from each firmware configuration; `platform-names-esp32*` (ILP32), mutants `platform-names-esp32-provider`, `-esp32-name`, `-esp32c6-name`, `-esp32s3-name` |
| `shortest_significand` (prims/shortest_decimal) | `#ifdef TOIT_FREERTOS`: dragonbox's compact cache | rendered `trusted` in either configuration |
| constants `TOIT_PAGE_SIZE`, `TOIT_PAGE_SIZE_LOG2` (heap/limits, heap/object_move, heap/scavenge_roots, model/objects) | 32 KB pages on the hosts, 4 KB on the devices | **proved with the device values too**: run.sh `device_entries` verifies the four ILP32 renderings again with `device-constants.txt` in `model/constants.h`, and since branch audit/device-config-coverage the 14 more that use a name whose definition depends on the page size (device-mc-check.sh: the decoder, the encoder and its traversals, ffi, sender, young-allocation, the marking and overflow renderings, scheduler-gc-targets, array-new, array-new-allocation, process-ids; before, those were proved with the hosts' 32 KB only) (the ghost exponent `TOIT_PAGE_SIZE_LOG2_NAT` follows; a mismatch must fail, the self-test `device-ghost-exponent-mismatch`) |
| `time_t matches the proof model` (prims/local_time.abi.cc) | time_t is 32 bits on i686, 64 on newlib | **proved with the device type too** (branch proofs/primitive-leftovers): `device-constants.txt` line `type time_t prims/local_time.h long long` (device-check.sh: `std::is_same` with each device's compile command); run.sh verifies prims/local_epoch and prims/time_info again in that copy (`local-epoch/ILP32-device`, `time-info/ILP32-device`; localtime_r's contract is a points-to of either width); the device mutants `local-epoch-sentinel` and `time-info-seconds-of-day` must fail there too (`device_mutant`, mutant.sh `MUTANT_DEVICE=1`). The C library contracts (mktime's weekday, localtime_r's field ranges) are then newlib's as well: mktime's checked in the toolchain's libc.a ("Findings") |
| ABI | char unsigned on the devices; int64/double aligned to 8 (4 in i686 structs); int32_t/uint32_t are long; long double, wchar_t differ | reviewed (reasons in the table): the plain-char uses are sign-independent, the typedefs have the same width and conversions, the VeriFast model has no padding facts, no rendering uses long double or wchar_t |

What the check does not compare: the declarations around a function
(class layouts beyond the constants the renderings use), callees that are
not rendered (their contracts are trusted on either configuration), and
the device compiler's translation of the same tokens.

**Device variants** (branch proofs/primitive-leftovers). Where the device
compiles other code, three routes, each without a new assumption:

* *The same text.* A device branch that was a bug (the mktime failure
  test, "Findings") now takes the host's code path: no difference left.
* *Another value or C library type, the same text*: `device-constants.txt`
  (the page size; since this branch also `type time_t prims/local_time.h
  long long`, newlib's 64-bit time_t); `device-model.sh` writes the
  devices' values into a copy of the 32-bit renderings, run.sh verifies the
  affected renderings there (`*/ILP32-device`, the `device_entries`
  groups), mutants marked `device_mutant` must fail there too, and
  device-check.sh checks each value against every device's compile
  command (`static_assert`, `std::is_same` for a type).
* *Other functions*: a sidecar with `@device TARGET` (one of the
  configurations of `verified/tools/device_config.sh`) is rendered from
  the AST of that firmware configuration instead of the host's:
  `clang-ast.sh --device` runs Clang with the unit's defines and include
  paths from the firmware's compile command, the device GCC's predefined
  macros (`-dM` under the unit's options; less GCC's `_FloatN` ones, which
  libstdc++ would declare overloads for) and system include directories in
  place of Clang's own (`-undef -nostdinc`), its language standard, and the
  32-bit target i686-unknown-elf for the C types those macros name (Clang
  has no Xtensa target; ESP-IDF's headers parse without an error there).
  The rendering is one for every target (the committed `.gen.c` and the
  32-bit copy are the same), verified for ILP32 only (`device_entry`;
  mutant.sh verifies a `@device` sidecar's mutants for ILP32 only), and
  its constant checks are compiled in that configuration
  (constants-check.sh, `// device: TARGET`). device-check.sh compares its
  functions on that target only: Clang's preprocessed tokens in the
  emulated configuration (`clang-TARGET/`) against the device GCC's, so
  that a divergence of the emulation (a feature test `-undef` does not
  remove, say) fails; the self-test `device-clang-divergence` plants one
  (`__has_builtin(__builtin_ia32_pause)`: true for Clang's i686, false
  for the Xtensa GCC). Used for the OS layer of the platform and
  architecture primitives (`prims/platform_esp32*.render`). The trusted
  part is the same as for the host renderings (Clang's AST, the
  translator), with the emulated configuration checked token by token
  against the firmware's preprocessor. Rendering such a sidecar needs
  ESP-IDF and the device toolchains (render.sh fails without them, where
  device-check.sh skips).

### The model-checker jobs (branch audit/device-config-coverage)

The ESBMC and CBMC jobs compile their harness with run.sh's command line
(`run.sh --list` prints each job's, both tiers): LP64 (`--64`), ILP32
(`--32`) and their variants. Until this branch every job of a host family
ran with the hosts' configuration only: ILP32 meant 32-bit words with the
hosts' 32 KB pages (src/top.h: 4 KB only with `TOIT_FREERTOS` or
`TOIT_HOST_SMALL_PAGES`) and the hosts' branches (no `TOIT_FREERTOS`, no
`TOIT_ESP32`, the -X flags instead of Kconfig). The classic ESP32 has 32-bit
words, 4 KB pages and its own branches. The variants:

* `ILP32-4k`: `-DTOIT_HOST_SMALL_PAGES` (src/top_small_pages.h), the
  devices' word width and page size, the hosts' branches. The heap-quota
  jobs have theirs written out in run.sh (branch fix/receive-quota-ilp32);
  `device_pages FAMILY` in model-check-jobs.sh gives any cpp_equivalence
  family one, right after its ILP32 job (44 families since this branch).
* `ILP32-esp32`: the ESP32 configuration (run.sh `ESP32_CONFIG`,
  `../harness/device_esp32.h`): the firmware's platform macros
  (`-DESP_PLATFORM -DESP32 -D__FREERTOS__`: TOIT_ESP32, TOIT_FREERTOS, 4 KB
  pages), the firmware's Kconfig values (`../harness/esp32/sdkconfig.h`,
  checked against the esp32 configuration by `device-check.sh`; the three
  floor settings symbolic over their Kconfig range 0 to 1024 KB) and
  ESP-IDF's `heap_caps_get_free_size` by its contract (H-CAPS: any `size_t`
  at each call, no effect; the jobs assert against the value the VM read).
  Jobs: `heap-quota-floor-grow`, `heap-quota-floor-external` (the floor,
  per step: every page and every external buffer leaves the floor plus the
  growth headroom free in the free system heap read for it), and
  `mailbox-delivery` (a queued message's device floor test, after its
  allocation: the free heap read is at least the floor). Mutants: the
  hosts' two floor mutants, the floor setting taken in bytes instead of KB
  (`heap-quota-floor-esp32-kconfig-unit`), the growth headroom dropped
  (`heap-quota-floor-esp32-no-headroom`), the message floor test admitting
  anything (`mailbox-delivery-esp32-floor`).
* Device jobs of their own (compiled with `-DTOIT_FREERTOS`, often with a
  chip's options): the `*-freertos` families, the device page backends,
  the heap ranges, the EC618 jobs, and since this branch `popcount-xtensa`
  (Utils::popcount as the Xtensa devices compile it, a byte loop over a
  table; the collector's destination addresses and the popcount primitive
  use it; the hosts' text uses the builtins).

`device-mc-check.sh` (section `cxx-device`, through `device-check.sh`)
decides which families need a device run: for every 32-bit job it compiles
the harness with Clang to LLVM IR (-O0, the job's -I/-D) and compares the
definitions reachable from `main` with and without
`-DTOIT_HOST_SMALL_PAGES` (pages), and preprocesses the harness with the
firmware's compile command (device GCC) and in the job's configuration,
comparing the tokens of every reachable function's source range
(branches; the harness's own functions excluded). A sensitive family needs
its variant (`ILP32-4k` or `ILP32-esp32` for pages, `ILP32-esp32` for
branches) or an entry of `device-coverage.txt` (covered by another job, not
compiled for the devices, or reviewed: why the property does not depend on
it); an unlisted one fails, and so does a stale entry. It also requires
every rendering that uses a page-derived name (the closure over macros,
fixpoints, predicates and contracts from TOIT_PAGE_SIZE) to be in run.sh's
`device_entries pages` group. Self-test: a variant removed from the
listing, an entry removed and a stale entry must each fail. Every run of
the matrix records each model-checker job's configuration
(`logs/model-check-config-TIER.tsv`; counts `mc_config_*` in the evidence;
since branch proofs/audit-leftovers the EC618 CBMC jobs, whose inputs its
GCC preprocesses before CBMC runs, as `32bit_4k_ec618`, before `host`).

Result (2026-12-02, esp32): 224 families of 32-bit jobs, 94
configuration-sensitive. Pages: 61, of which 52 have an `ILP32-4k` or
`ILP32-esp32` variant (44 of them new), 3 are covered by a `-freertos` or
ESP32 job of the same harness, 6 are the hosts' OS layer or snapshot
reader. Branches: 54 families, of which 3 have `ILP32-esp32` variants
(new); for the others each differing function is covered by a device job
of another family (16 entries: popcount-xtensa for the compaction and
sweep jobs, the `-freertos`, ESP32 and spare selection jobs) or listed
with its reason (the floor only
refuses, host-only bookkeeping, a host debugging aid, the trace cap and
the encoding buffer size the properties are parametric in). Renderings
with page-derived names: 18 verified with the devices' page size (14 of
them new), 1 listed. Every device variant passed and every new mutant was
killed; no property that holds on the hosts' configuration failed with
the devices'. Not covered by this check then: the struct layout of the
device ABI (int64 and double 8-aligned on the devices, 4 in i686 structs:
the jobs are i386 builds) and the RISC-V, S3 and EC618 configurations
(the branch comparison used the esp32 firmware only): both since branch
audit/device-abi-layout ("The device ABI" below). The table per family:
opentoit-sandbox-artifacts/device-config-audit/README.md.

Since branch proofs/audit-leftovers (2026-12-03): `Process::sandbox_start_check`
(the start mark) is proved in all five configurations (job `sandbox-start`,
harness sandbox_start.cc; docs/sandbox-guarantee.md 1.2 "The start mark";
its ILP32 job found the overflow of the mark for two 32-bit host flags,
fixed). Of the "reviewed" entries of device-coverage.txt, 27 are runs now:
the 16 floor-branch families (the heap-quota invariant jobs grow, external
and run, the three mailbox-quota jobs, mailbox-removal, process-send-body,
process-blob-allocation, the scheduler jobs delivery, notify, gc-scan,
worker-handoff, teardown, event-monitor-lifetime, gc-process-epoch) have
`ILP32-esp32` variants (model-check-jobs.sh `device_esp32`; the heap-quota
ones written out in run.sh), the 10 encode-trace families too (the devices'
40-frame cap), and encode-error-body is covered by
`encode-error-body-device-buffer/ILP32-abi` (run.sh `cpp_variant`: the
devices' 2 KB buffer substituted in a copy of primitive_core.cc, which the
ESP32 configuration does not compile without ESP-IDF and FreeRTOS). What
stays reviewed: the hosts' OS layer and snapshot reader (not compiled for
the devices), v2_validate (a host debugging aid, empty on the devices),
freertos-wait and ec618-event-worker-start (device jobs whose stand-ins
are symbolic, the firmware's constants one instance), the EC618's absent
floor (one of the hosts' symbolic floor settings), gc-heap-reservation's
char (hosts only) and one rendering's comment word. The
EC618's text of the floor functions differs from the ESP32's, so the newly
run families have `@ec618` entries for them (28, reviewed as the floor
families' were: no floor there, the hosts' floor-0 case).

### The device ABI (branch audit/device-abi-layout)

The proofs' 32-bit configuration is i686's data layout; the devices' is
not. Measured (abi-probe.cc, compiled for each configuration): on all
four devices (classic ESP32, ESP32-S3: Xtensa; ESP32-C6: RISC-V; EC618:
ARM Cortex-M3) int64, uint64 and double are 8-aligned inside structs (4
in i686 structs), plain char is unsigned (Xtensa too), all are
little-endian with arithmetic right shifts; the EC618 packs a small
enumeration into a byte (`-fshort-enums`, 4 bytes elsewhere);
`max_align_t` is 16-aligned on the C6 (its long double), 8 on the others
(-malign-double i686: 8); long double and wchar_t differ (no proved code
uses them); int32_t is long under newlib. No measured record has a
bit-field (layouts fails on one).

What the tools model:

* **VeriFast** (ILP32 renderings): a struct is its members' chunks, so
  only the scalars' sizes matter (the devices' too); no rendering may use
  a struct's layout (device-check.sh fails on a sizeof or offsetof of a
  struct, padding or a struct taken apart into bytes in a rendering: none
  does). Its char is signed: each rendered function's unit is compiled to
  LLVM IR as it is and with `-funsigned-char` (and with `-malign-double`),
  and a function whose IR differs needs an entry (device-layout.txt
  `render`): of 594 rendered functions only `format_fixed_double` differs
  with unsigned char (it compares bytes with '.', 'e', 'E' for equality:
  sign-independent), none with the 64-bit alignment.
* **ESBMC `--32`**: Clang's i686 sizeof, offsetof and alignof, ESBMC's
  own member placement (64-bit members 8-aligned), signed char. The
  ILP32-abi variant (run.sh `device_abi`, `DEVICE_ABI_FLAGS`:
  `--32 -Wp,-malign-double -funsigned-char -DTOIT_HOST_SMALL_PAGES`) is
  the devices' layout and char throughout (with their page size).
  device-mc-check.sh decides who needs it: every 32-bit job's reachable
  definitions and the struct types they use, compiled as they are, with
  `-malign-double` (abi) and with `-funsigned-char` (char), alignment
  hints, dereferenceable sizes and struct field indices aside (the model
  checkers address members by name). Result: 31 families depend on the
  64-bit alignment (the snapshots of Process, PolicyQuotas,
  Scheduler::ExitState, the FFI context the core-entry harness clears with
  sizeof, a harness record with an int64), 4 on char (two environment
  tests by equality, a harness's expected tag, the hosts' OS layer). All
  but the hosts' OS layer run as ILP32-abi (32 families with
  `snapshot-reach`; 4 of them in the slow tier); every variant verifies.
  Self-tests: a variant removed (abi and char), a stale entry.
* **The layouts** (device-check.sh `layouts`, device-layout.txt): the
  struct types the 32-bit jobs' code uses (used-types.txt: 113, of which
  88 named in layout-probe.h's headers; the rest are declared in .cc
  files, harness or OS-specific, none with a 64-bit alignment difference
  unlisted) are measured member by member (591 values) in i686 (host),
  the ILP32-abi model (abi) and with each device's compile command, and
  compared: 13 records differ between host and abi (the 64-bit members:
  Process, its HeapStats, PolicyQuotas, PrimitivePolicy, ProcessGroup,
  Scheduler and its ExitState, Interpreter::Result, SandboxRestartDamper
  and its Entry, Timer, OutOfMemoryReportLimiter, toit_v2_context), each
  listed with how the proofs cover it; 22 record/target pairs differ
  between abi and a device, all declarations (the hosts' simulated heap
  counter in Process, Mutex, the hosts' snapshot reader) or the EC618's
  short enums (ObjectHeap, PrimitivePolicy), each listed; abi-probe's
  facts in the abi model are each device's but long double, wchar_t, the
  int32_t typedef, the C6's max_align_t, the EC618's enums and biggest
  alignment (listed). So the ILP32-abi model is the devices' layout for
  every probed struct whose declaration the devices share. Self-tests
  (`--self-test`): an abi, a config and a render entry removed, a stale
  entry, and a copy of src/ with an int64 and a device-only member
  planted in OSPageExtent.
* **Branches on all four devices**: device-mc-check.sh compares every
  reachable function with the ESP32, S3, C6 and EC618 firmware
  configurations (device_config.sh now configures the EC618's CMake
  build); an ILP32-esp32 variant covers another target where the
  function's device text is the ESP32's. The S3 and C6 add nothing; the
  EC618 adds its floor functions (no floor), ARM's aligned marking
  (covered by gc-mark-all-aligned) and an EC618 job's FreeRTOS constants
  (device-coverage.txt).
* **The FFI layout on the EC618**: device_layout_check.sh (section
  `layout-device`) now builds the core's Rust for thumbv7m-none-eabi
  against the EC618's C++: 400 values agree.

Heap objects' 64-bit payloads (Double, LargeInteger, the int64 fields of
instances) are at word offsets, 4-aligned on 32-bit heaps: the C++ reads
and writes them with memcpy (`HeapObject::_int64_at`), so no 8-aligned
load is assumed (and on these cores a 4-aligned 64-bit access is two word
accesses).

Since branch proofs/audit-leftovers every used type is measured or listed:
the 27 the probe missed (declared in .cc files or headers layout-probe.h
does not include, or empty classes) are 17 measured now: 3 empty heap
object classes (ByteArray, String, Task: sizeof and alignof), 14 by probe
units (device-layout.txt `unit FILE`: the probe includes the .cc file or
header, as the harnesses do, and measures it in every configuration: the
frame walker, the sweep's three records, the scavenge visitor, the
encoder's frame callback and visitors, the marking shim, the nesting
tracker, the timer resource group, the method-table literal, the hosts'
two snapshot allocators), none of which differs between host, abi and a
device but by declaration (the snapshot allocators are not on the
devices); 10 are listed `unmeasured` with why no job depends on their
layout (the EC618 and ESP32 OS layers' records and event mailboxes:
pointers, 32-bit integers, fixed 32-bit enums, reached by name; the
harnesses' own types). A used type neither measured nor listed fails, a
stale entry fails (self-tests: a unit and an unmeasured entry removed, a
stale entry, an int64 planted in a .cc file's record). Not covered: the
device compiler's code for the same layout (the codegen sections), and
records the jobs do not reach.

**No byte view of a polymorphic object** (poly-view-check.sh, run by
device-mc-check.sh; branch proofs/audit-leftovers): ESBMC lays out a class
that holds a vtable pointer (itself, a base, or a member, as Process holds
OldSpace through ObjectHeap and TwoSpaceHeap) otherwise than Clang, so a
harness may look at such an object through its bytes only through
`cxxv::Snapshot` (which covers ESBMC's extent). The check parses every
job's harness with clang-query (500 distinct configurations, about 20 s)
and fails on a sizeof of such a class (but as Snapshot's template argument
or an allocation size), a cast of a pointer to one to a pointer to a
scalar type, a mem* call on one, or a pointer to one passed as a void
pointer to a function whose body takes a byte view of a void pointer; a
line may carry a `poly-view: REASON` comment (one does: a count bound in
timer_create.cc). Result: none. Self-test: each kind planted in a harness
is reported; a snapshot, an allocation, an address and a justified line
are not.

## Known model-checker pitfalls

Shapes ESBMC 8.6 translates into another program than the source says
(branch proofs/esbmc-lambda-audit; reproducers and the audit in the notes,
`opentoit-sandbox-artifacts/esbmc-lambda-audit/`). A job whose input has
one checks the wrong program: it can pass falsely or fail spuriously.

**Two lambdas of one function, one template** (checked: mc-pitfall-check.sh,
run by device-mc-check.sh). ESBMC names a template specialization by its
Clang USR, and the USR of a closure type is its enclosing function's plus
`@Sa`, without a discriminator. Two specializations of one template whose
arguments differ only in closure types of one function (two lambdas passed
to `List::each`, `remove_wherever`, `v2_allocate`, a class template such as
`Holder<L>`, or a member template of one class template specialization)
get one name: ESBMC keeps both bodies (the second renamed `...@tu1` in its
symbol table) but ONE set of parameter symbols, typed by the first
specialization's closure. The second call's closure is converted to the
first's type: captures past the first's size are out of bounds, members of
another type or order give alignment failures, wrong values or a solver
crash (bitwuzla, Z3), and with `--no-pointer-check` a wrong assertion
passes (cases.cc, case 25). Equal closure layouts happen to work. What
counts as one function: blocks of one function, a constructor, namespace
scope (all of it), and the call operators of sibling lambdas (their inner
lambdas collide). Not affected: lambdas of two functions (also two
overloads, two member functions, two translation units), a lambda and a
named function object, nested lambdas (inner and outer), one lambda passed
twice, instantiations of one function template (f<int>, f<long>), member
templates of two class template specializations (`std::function<A>` and
`std::function<B>` built from lambdas), generic lambdas in practice (ESBMC
reads their captures directly; C++14, not used by the jobs). CBMC 6.11 does
not parse lambdas at all (its jobs are C).

The check parses every ESBMC entry's input (jobs, findings and mutants,
about 1500 distinct inputs, about 3 minutes) with clang-query: the
specializations with a closure type among their template arguments
(dumped: the arguments, a member's class arguments), the lambdas'
enclosing functions; two specializations of one template collide when
their arguments are equal with every closure replaced by its function.
`--symbols` cross-checks with ESBMC's own symbol table of every job
(`--symbol-table-only`, a renamed `@tu` symbol of a closure
specialization; about 15 minutes): every job ESBMC renamed one in must be
one the clang query reports (in the audit, both found the same 40 jobs on
the base). Not seen by the clang query: two lambdas from one macro
expansion at one location, closures inside a template argument pack.
Self-test: nine colliding shapes and two conditionals planted in a harness
are reported, seven shapes ESBMC gets right are not, a listed collision is
a note and a stale entry fails. The audit (December 2026) found two collisions:
`toit_v2_allocate_exception` (two lambdas to `v2_allocate`; 25 jobs of
core-entry, core-entry-checked, prepare-process-v2,
process-blob-allocation, program-class-ids-native, program-heap-native,
task-start, task-transfer and 84 mutant inputs): its second lambda is a
named function object now (the compiled object is byte-identical on the
host and the ESP32 but for debug information); and
`ObjectHeap::rust_gc_apply_verdicts` (three lambdas to `remove_wherever`;
heap-quota-rust-external, -grow, -step and 28 mutant inputs): each list's
pass is a function of its own with one lambda now
(`rust_gc_apply_callback_verdicts`, `rust_gc_apply_vm_verdicts`; the same
operations in the same order, the host object byte-identical with the
options off), and the gc-nodes families (mc-mutants/gc-nodes.sh, harness
gc_nodes.cc) check the count, fill and apply functions. Neither function
is reachable from the affected jobs' main (no reference to it in their
units' LLVM IR), so their earlier verdicts stand. Write a callable of its
own function or a named function object instead.

**A member access on a conditional of class type** (checked:
mc-pitfall-check.sh). `(c ? a : b).append(x)` with two `LinkedFifo`
lvalues appended to a copy in ESBMC 8.6 (met writing the gc_nodes harness;
`ternary_fifo.cc` in the notes; a small aggregate is
handled right, `ternary.cc`). The check fails on a member access, member
call or overloaded operator whose object is a class-typed conditional
(`?:` or `?:` without middle operand). Write if/else or `(c ? &a :
&b)->append(x)`; a reference bound to the conditional is handled right.
None in the jobs.

**A call of a function without a body** (checked: mc-callee-check.sh, gate
section `cxx-mc-callee`). ESBMC gives such a call an arbitrary result and NO
effects, with a warning in the job's log only (CBMC reports the call, if the
job reaches it, as a failed property). The warning "no body for function X#"
does not name the function if it has a parameter of a class type: X is
then the type of the last such parameter (`roots(Program*, Visitor*)`
is reported as `Visitor#`). A log without the function's name is no
evidence for such a function. A harness that extracts
functions of `src/` depends on the names they call. When a function there is
split or renamed, the extraction may still succeed and take the short
wrapper, whose callee then has no body: the job no longer runs the code it
is about. It fails only if a property asserts what that code had to do; a job
that assumes it (`CXXV_ASSUME`) passes with nothing checked, and only its
mutants and reach controls show it. Met when round 4b was merged (December
2026): `collect_minor()` had become a loop around `collect_minor_once()` on
another branch, and the jobs `entry-glue-minor*` (retired since) ran without
the collector's glue; and 14 jobs of the experimental configuration did not
compile, which `run.sh --list` does not notice. The check compiles every
entry's input with Clang (about 1750, mutants included), takes what `main`
and the static initializers reach in the call graph, and wants every function
and object without a definition in `mc-no-body.txt`, per harness, with one of
these kinds:

| Kind | Meaning |
|---|---|
| `library` | the C and C++ libraries, the checkers' own functions, the `nondet_*` inputs: the checker has a model of them, or they only stop the run |
| `any-result` | called; its arbitrary result covers every result of the real function, and the real one has no effect the properties depend on |
| `no-effect` | called; the real function writes, and the reason says which writes are dropped and why no property reads them |
| `not-reached` | in the call graph, but no path of the job calls it; the reason says how that was decided |

`cxx-mc-callee` runs no checker: it takes the call graph of every input,
mutants included, so it also finds a lost body behind a call that no run
reaches, and it wants a reason in `mc-no-body.txt`. An OBJECT that the harness
itself declares `extern` is arbitrary on purpose and needs no entry; a
function always does. A static data member without a definition (`Flags::x`)
is NOT arbitrary: ESBMC reads 0 unless the harness writes it, so its entry
says who writes it or why 0 is enough. The entries are a reviewed text, not a
proof (those carried over from round 4b were reviewed on that tree). Not
seen: an overload that lost its body beside a listed one (names are compared
without parameters), the virtual functions of a class whose table is itself
without a definition, and what a stub WITH a body leaves out. Self-test: a
callee planted in the extracted `TimerEventSource::on_unregister_resource`
of a real job (`timer-arm/ILP32`), a function the harness only declares, a
member function, a static initializer's callee, an input that does not
compile, and stale or incomplete entries are reported; an `extern` object
and a function `main` does not reach are not.

**A function under test that lost its body, in the job itself** (checked
by the job when its area file calls `reached_undefined` of
reached-undefined.sh; self-test: gate section `reached-undefined-self-test`).
ESBMC gives a call of a function without a body an arbitrary result and no
effects, with a warning in the job's log only. A harness that extracts the
functions under test of `src/` by name depends on the names they call: when
one is split or renamed there, the extraction may still succeed and take the
short wrapper, whose callee then has no body, and the job passes without the
code it is about (met when round 4b was merged: `collect_minor()` had become a
loop around `collect_minor_once()`). After the run, `reached_undefined` fails
the job if ESBMC reached a function without a body that the family does not
name as known. On this tree no area file calls it: the `entry-glue*` and
`stack-view*` families it was written for were retired with the C++ glue. It
reads what the solver met in this run, so it says that the call is on a path
the job explores; it covers the families that call it only, and only a run
that the tier made. The warning "no body for function X#" does not name the
function if it has a parameter of a class type: X is then the type of the
last such parameter (`on_unregister_resource(Locker&, Resource*)` is
reported as `Resource#`), else the method's name without its class; so the
script compiles the harness with the run's options and wants every function
without a body that the name can stand for on the family's list, by its
qualified name; of an overloaded function without a body only one is
accepted. It does not see an overload that lost its body beside one that is
listed as known, nor a virtual function without a body of a class whose table
is not in the harness. The self-test runs `timer-arm/ILP32` (symbolic
execution only) as it is and with
`TimerEventSource::on_unregister_resource` lost from its extracted text, and
small harnesses whose functions share the printed name. Which functions a
warning can stand for is read off the format that ESBMC 8.6.0 prints. When
ESBMC is updated, repeat the signature check (`guard-signatures/check.sh
CHECKOUT WORK` in the project's artifacts, directory `mc-entry-glue`;
seconds, no solver): ESBMC prints the warning of each of 86 functions of
different signatures, and each must be a candidate for its own text at 32 and
64 bits. The self-test has 28 of them.

**A row that disappears** (checked: mc-rows-check.sh, gate section
`cxx-mc-rows`). `mc-rows.txt` has every row of `run.sh --list`, one a line and
sorted, so that a merge of two branches gives the union of their rows; the
check wants exactly these rows. `--list` names a job that was selected and
could not be prepared, but a wrapper that prepares before it calls
`filtered_out` or `mc_select` (`ec618_heap_range`, `esp32_heap_range`, ...)
returns unseen: for those rows the table is the only net. After adding or
removing a job: `mc-rows-check.sh --update`, and read what it prints.

**Integers through pointers** (not checked mechanically). An integer that
is no object's address (`Smi::from(i)` used as an object, 0x1000 as
external memory, a nondet key word) does not round-trip through a pointer:
`(uword) reinterpret_cast<HeapObject*>(1) != 1` in ESBMC's model (it makes
an invalid or some other object). A value that stands for an address must
be the address of a real object (a pool in the harness).

**Stores through computed addresses** (a cost, not another program; met
writing gc_rebuild.cc, a harness removed on 2026-12-26, opentoit-sandbox-artifacts/gc-page-rebuild). ESBMC's
value sets are per object: a load from a malloc'd table at any offset may
be anything ever stored into the table, and an integer made from a pointer
keeps that pointer's objects. A store through an address computed from
such a load (`write_sentinel_at(chunks[i]->start() + (tused[i] << 2))`)
becomes a conditional update of every field of every such object, and a
list's anchor is among the pages its iterator may yield, so the object
holding the anchor (the heap, inside the process) was among them: the
solver ran out of memory at 8 GB. What made the job tractable: the heap
under test an object of its own; page, metadata and root-value addresses
as integers without provenance (a nondet value assumed equal to the
address); constant counts per job (symbolic table offsets cost as much);
stubs that compare page pointers instead of reading their fields; the
harness's own list checks through the descriptors' links, not a walk.

## What remains trusted in the C++

* VeriFast itself; Clang's AST (the translator prints what Clang parsed);
  the translator's rules (small, documented, each an error when not
  applicable). Among them the implementation-defined behaviour the C++
  relies on, as GCC and Clang define it (and C++20 standardizes): the
  modular conversions of `truncating` and `unsigned-word-conversion`, and
  since wave 9 the arithmetic right shift of a negative int64 (rendered as
  the same floor division without a negative shift).
* The C library's contracts as the sidecars state them (memcpy, memmove,
  memset: the bytes they touch); since wave 9 memcpy from a float or
  double local (`prims/put_float.render`: VeriFast has no lemma turning a
  float's chunk into bytes) and VeriFast's own double-to-float conversion
  (total, as IEC 60559 defines it); since wave 10 libm's fmod, sqrt,
  ceil, floor and trunc (`prims/float_ops.render`: `requires true; ensures
  true;`, they touch no memory; float_round's `round` was the first).
  The same contracts are the devices' C library's (newlib) where a proof
  runs in the device configuration: since branch proofs/primitive-leftovers
  the local-time ones (mktime: the weekday stored only on success,
  checked in the toolchain's libc.a; localtime_r: C11's field ranges), the
  same contracts the host proofs state for glibc, not new ones.
* The bridges `stack` and `heap` (CONTRACTS.toml): that the predicates are
  what the allocator and GC establish (TRUSTED.md V2).
* Not among them: the `checked-by` functions (double_to_int64,
  smi_product, branch proofs/primitive-leftovers), whose contracts
  VeriFast uses and ESBMC jobs prove against their bodies for every input
  (what is trusted there is the model checker's C semantics, as for every
  model-checker job, and that the job's assertions state the contract:
  reviewed, the harness comments name them).
* The contract-only functions: `Double::value`,
  `unsigned_cast`, `Scheduler::gc`, `v2_report_allocation_failure`, the allocator (`allocate_stack`,
  `allocate_byte_array`, and for the decoder `allocate_string`,
  `allocate_array`, `allocate_instance`, `allocate_double`,
  `allocate_large_integer`, the external string and byte array over a
  message's block: CONTRACTS.toml),
  `Array::max_length_in_process`, `Process::true_object`,
  the write barrier and the error roots, the named
  assumptions (CONTRACTS.toml `[[assumption]]`: the GC's `gc_owns`;
  at the boundary `gc_equiv_trans`, `stack_copy_equiv`, `prim_retry`;
  the encoder's `two_pass_room` and the decoder's six IPC assumptions
  were removed by branch ipc/prove-assumptions), the boundary's model (Scheduler::gc, the policy table, each
  primitive's contract `Primitive_Entry`), the receive side's model (a process's mailbox and
  arguments slots, the finalizer queue), the
  policy reads, HeapTagScope, the
  program roots, `fail`. Each is still compared with its source when it is
  a `@render ... trusted`; the others are plain prototypes.
* Wave 12's trusted specifications (each with why there is no proved
  alternative): the 23 builtin-class-id getters of
  `loader/builtin_classes.render` (`result == nth(INDEX, ws)` over the raw
  table: the getters are generated by a macro, so the translator cannot
  compare their text; ESBMC `program-class-ids-native` checks every
  native getter against its slot and every index on both widths);
  `classes_agree` in `prog_ok_from_check` (the model's uninterpreted
  `class_tag` and `class_fields` are the program's class bits for the
  builtin classes: what those functions stand for, the heap bridge's
  part; making them defined would change the heap predicate every proof
  uses); the bit_cast instances of `prims/float_raw.render` (`requires
  true; ensures true;`, as the encoder's and decoder's: VeriFast has no
  lemma between a float's chunk and its bytes); the translator's
  rendering of an int64 `>>` by a run-time count as `asr_int64` (the
  arithmetic shift GCC and Clang define, written as the floor division
  without a shift of a negative value: the same trust as wave 9's `>>=`
  by a literal); the List<uint16> projections (`List_uint16_length`,
  `List_uint16_data`, hand-written like the BytecodeList ones).
* The link between the install-time check of the builtin classes and
  `prog_ok` in the `process` predicate (wave 12): what
  `V2Verifier::builtin_classes_error` returns is proved
  (`loader/builtin_classes.render`), and v2_verify refuses a program for
  which it is not null; that every untrusted process runs a program
  v2_verify accepted is reviewed, as for the error roots below.
* The link between the loader's check and the `process` predicate (wave
  8): the predicate's `error_roots_ok` for its program (the error roots are distinct heap
  references above the immediate errors) is what
  `Program::has_valid_error_roots` returns (proved,
  `loader/error_roots.render`), and ProcessGroup::create refuses a program
  for which it is false; that every process runs a program that went
  through ProcessGroup::create (its group's program) is reviewed, not
  proved, like the other facts the loader supplies (the page count, the
  class-id table).
* Everything not attempted (table above).

## Files

* `model/`: the object model (`objects.render`, generated `objects.gen.h/.c`),
  the constant table, `arith.gh` (shift and mask lemmas), `model.cfg`,
  `retry.h` (wave 8: the retry protocol's `oom_error`, `oom_unchanged`
  and the loader-checked error-root facts, for the renderings that use
  them).
* `loader/error_roots.render` (wave 8): the loader's error-root check.
* `loader/builtin_classes.render` (wave 12): the install-time check of the
  builtin classes (what `prog_ok` rests on); its native counterpart and
  image_layout_error's are `../harness/install_image_checks.cc` (ESBMC).
* `encoder/`, `decoder/`, `ffi/`, `prims/`, `utf8/`: the targets (sidecar
  and generated files); `encoder/cardinal.h`/`.c` (the cardinal's byte
  bound, proved with Z3 so that the encoder verifies with the default
  prover), `model/llong.gh` (a prelude conversion VeriFast lacks),
  `model/radix.h`/`.c` (read_cardinal's digit bound, Z3).
* `rust/`: the Rust accessors (VeriFast), the Verus permission trial, the
  census.
* `render.sh` (translator, both widths), `prefetch-ast.sh` (Clang dumps in
  parallel), `clang-ast.sh`, `constants-check.sh`, `mutant.sh`, `run.sh`,
  `metrics.sh`, `vf.sh`; `model-check-jobs.sh` (the slow tier and the
  per-job memory caps, "Two tiers"); `slow-tier.sh` (the slow tier of one
  word width as one command, with a summary table, "Evidence at every
  gate run"); `mc-verdict.sh`, `mc-recheck.sh`, `mc-verdict-self-test.sh`
  and `tests/mc_verdict_selftest.c`: how a mutant's verdict is decided,
  the recheck of a first violation of another harness assertion, and
  their self-test ("How a mutant's verdict is decided"); `spawner.sh` and
  `spawner-self-test.sh`: run.sh's jobs, their records and the closing
  consistency line ("The job spawner").
* `device-check.sh`, `device-differences.toml`, `device-constants.txt`,
  `device-model.sh`: the renderings under the device configuration;
  `device-mc-check.sh`, `device-coverage.txt`: the model-checker jobs and
  the page-derived renderings under it ("The device configuration");
  `mc-pitfall-check.sh`, `mc-pitfall-known.txt`: no ESBMC input has a
  shape ESBMC translates into another program ("Known model-checker
  pitfalls");
  `layout-probe.h`, `device-layout.txt`, `abi-probe.cc`: the struct
  layouts and ABI facts in the proofs' models and on the devices ("The
  device ABI").
* `probes/`, `shim/`, `fcshim/`, `framac.sh`, `cn.sh`, `cxx-ast.sh`: the
  pilot's probes of other tools and of the C++ front end.
