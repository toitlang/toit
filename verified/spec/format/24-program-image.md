<!-- Copyright (C) 2026 Toit contributors. -->
# 24. The program image, read in place by verified code

The sandbox's theorem (`theorem_process`, docs/sandbox-guarantee.md) has
the loader's contract `theorem::loaded` as a hypothesis: the tables the
core runs represent an abstract program the verifier accepted, whose
program heap satisfies `loaded_ok`, and the machine represents the
spec's initial state. Until this note nothing established it. The
verifier checked a copy of the program built by plain Rust
(`verified/vmverify/src/from_vm.rs`, 809 lines, no specification) from
tables that C++ computed (`v2_program_tables`, `V2MethodTable`), after
two C++ checks of which one has no proof (`builtin_roots_error`) and one
no 64-bit verdict (`image_layout_error`). The core then got the same
kind of table pointers from C++ at every run and took the abstract
program, the certificate and the verifier mode from three
`Ghost::assume_new`s (`ffi::toit_v2_run`).

This note makes "what the verifier accepted is what the core runs" a
proved fact, up to an explicitly named and much narrower trusted base.
No bytecode, certificate or image format changes; the verification
epoch changes (new acceptance conditions).

## The chain, before

Every structure on the way from the image bytes to the core's run, who
reads it, what is assumed about it and where that is established.
"Image" is the program's flash allocation (devices) or the image memory
of a snapshot read on a host: a `Program` object (the C++ class, its
`FlashAllocation` header first), its program heap (object blocks) and
its off-heap tables, every pointer relocated to an absolute address.

| # | Structure | Read by | Assumed | Established (before) |
|---|---|---|---|---|
| 1 | image range `[start, start+size)` | all | mapped, unchanged after the verdict | trusted: flash is written only by the install path; header checksum and epoch bind the verdict bit |
| 2 | `Program` fields: table pointers and lengths (globals, literals, dispatch, class bits, class check ids, interface check offsets, bytecodes), max height, fixed arrays (invoke offsets, roots, builtin ids, entry points) | C++ (`v2_program_tables`) at install and at every run | every table lies in the image, aligned | C++ `image_layout_error`: ESBMC on ILP32 only, **no LP64 verdict** |
| 3 | method records (last literal, a byte array "TMT2") | C++ `V2MethodTable::compute` at install and launch; the verifier and the core get `table->records()` | header and records inside the image; in place if 4-aligned, else **a RAM copy made by C++** | C++ (ESBMC `v2-table-compute`, `v2-table-bounds`, `v2-table-install`) |
| 4 | method headers in the bytecodes (`table_ok`) | verifier, core (no bounds checks) | inside the bytecodes, canonical | Verus `x_table_ok` in vmverify (and C++ `v2_validate_records`) |
| 5 | typed views of 2-4 for the verifier (`VProgram` slices) | vmverify | the slices are the memory | `from_vm::table` (plain `unsafe`) |
| 6 | builtin class ids (23 smis) | vmverify (decoded), core (`Table<usize>`, decoded per use) | smis in `0..=0xffff` | plain Rust (`from_vm::convert`) |
| 7 | roots (35), literals, initial globals: words → abstract values | vmverify | each a smi or a word-aligned object address in the image | plain Rust (`from_vm::Objects::value`) |
| 8 | program heap objects reachable from 7: numbering (breadth first), decoding (header, class tag, fields, lengths, contents, external byte arrays and strings) | vmverify | the decoding is the one the core's heap model (`view::word_val`, `str_ok`, byte arrays) gives the same memory | plain Rust (`from_vm::Objects::object`); tested by the differential tool and unit tests |
| 9 | `loaded_ok` of 7-8 | vmverify | – | **proved** (`heap_check::x_loaded_ok_stream`) |
| 10 | `accepts` of 2-7 with the shipped certificate and the policy's table | vmverify | – | **proved** (`cert::verify_shipped`, `x_wf_program2`, `x_table_ok`) |
| 11 | composition of 9 and 10 into "accepted" | vmverify `verify.rs` | – | plain Rust ("TRUSTED: the verdict") |
| 12 | builtin classes (tags, field counts) the C++ relies on | C++ | – | VeriFast (`builtin_classes_error`) |
| 13 | builtin roots (null/true/false oddballs of their classes, empty array, out-of-memory exception, string roots) | C++ | – | C++ `builtin_roots_error`, **no verdict** |
| 14 | the verdict record: verdict bit, epoch, checksum | C++ at install (`install_verdict`), at launch (`program_verified`, `runs_verified`) | the bit is set only after 9-13 accepted this image | trusted (C++, reviewed; checksum covers the bytes) |
| 15 | the tables the core runs at every run | C++ `v2_program_tables` → `toit_v2_run` → `Table::from_raw` | the same pointers as at verification | trusted (same C++ function, same image; but see 3: the records may be a different RAM copy) |
| 16 | the abstract program, certificate, mode of the run | core `toit_v2_run` | the ones of 10 | **`Ghost::assume_new` ×3** |
| 17 | `prog_rel`: core tables represent the abstract program, roots and literals encode its values under the heap model's addresses | core | – | part of `loaded`, **assumed** |
| 18 | the heap model's program-heap objects (`Heap::new`) | core | they are the objects of 8 at their addresses, permissions disjoint from each other and from the tables of 15 | **assumed** (derivation point); see "Findings" |
| 19 | the initial state: stack, task, frame, process globals = image globals | C++ `prepare_process_v2`, process creation | `m.g == initial_state(...)`, `refines` | **assumed** (`machine::run`'s `assume_new`) |
| 20 | the process' mode (`unchecked` 0 for untrusted) | core from the context | equals the verified mode | trusted (C++ sets it) |

## Findings while writing the table

1. **Overlapping permissions.** The method records are the content of the
   last literal, a byte array of the program heap, and that literal is an
   object of the heap model (every literal is reachable). The core derived
   a `Table<u32>` over the records (`Table::from_raw`) and `Heap::new`
   the content-byte permissions of the same memory. Through vstd's axioms
   two live permissions of one address are contradictory, so the ghost
   context of every run was inconsistent: the run loop's proofs would hold
   vacuously (docs/sandbox-guarantee.md 2.3 named this as a possibility,
   "a program table inside program-heap storage"; it was the case for
   every program). Likewise nothing excluded a crafted image whose tables
   overlap each other or an object, or whose objects overlap.
2. The records the core ran could be a RAM copy made by C++
   (`V2MethodTable::install`, unaligned records): then 15 was not even
   the same memory as the image.
3. At install time the image's first bytes (the allocation header with
   the size and the checksum) are not written yet; at run time they are.
   "The same bytes" can only mean the bytes after the header, and the
   run-time size (`size_no_assets`, page-rounded) may exceed the install
   size.

## The route

Two routes were possible: (A) prove `from_vm.rs` as it is, against a
specification relating its result to the memory the core reads later;
(B) remove the conversion: one verified reader, shared by verifier and
core, reads the image in place. Both need the same specification (what
the image bytes mean); (A) keeps C++ computing the tables (2, 3, 15)
and needs a proof that two C++ computations agree, (B) does not. A
position-independent image format (format-3 study, T1) is not needed
for (B): the reader checks absolute pointers against the image range,
and verifier and core read the same addresses.

**Chosen: (B) without a format change.** The image reader
`verified/core/src/image.rs` (Verus, in the core crate so that the core
and vmverify share it, and an input of the verification epoch) reads
the image bytes as one byte slice, derived at one trusted point on each
side. It:

* reads the `Program` fields at their offsets (layout-checked against
  the C++ class, both widths), checks every table inside the image,
  aligned, and the tables pairwise disjoint (replaces `image_layout_error`
  and the part of `V2MethodTable::compute` the core relied on); the
  method records are found from the last literal by the reader itself,
  in place (4-aligned, else rejected);
* decodes builtin ids, roots, literals, initial globals and every
  reachable object (the specification `obj_rel` is the core's heap model
  read on image bytes), numbering objects breadth first, with a coverage
  bitmap (one bit per image word) that marks every object's words, every
  external content and every table, and rejects any overlap; the
  method-table literal is not a literal of the abstract program (the
  compiler appends it after the code; no instruction loads it), so its
  object is not in the heap model and its content is a table only;
* checks the builtin roots and classes the C++ relies on (replaces
  `builtin_roots_error`; `builtin_classes_error` stays, proved with
  VeriFast, and runs on the decoded program as before);
* composes the heap check, `x_wf_program2`, `x_table_ok` and
  `cert::verify_shipped` into one verified verdict whose postcondition
  is `image_ok(start, bytes, trusted, pa)`: some prefix of the image
  bytes has a layout, an abstract program, a heap, initial globals and
  object addresses that are exactly the bytes' meaning (`image_rel`),
  and a certificate with the policy's table `pa` that `accepts`, with
  `loaded_ok`, the builtin roots and every fact of `prog_rel` that does
  not mention the run-time heap.

At run time `toit_v2_run` derives the same byte slice and calls the
verified `Program::from_image`, which reads the layout again (cheap:
the `Program` fields and the records' header), builds the core's tables
as views of the image (one trusted cast per element type: the target is
little endian) and takes the abstract program, certificate and heap
witness by `choose` from `image_ok`, which the `Accepted` token states
(the token's creation is the verdict record's meaning). `prog_rel` is
then proved, not assumed (`image::lemma_prog_rel`), and
`theorem::theorem_loaded` derives `loaded` from the token, the tables
and the C++ contract of the initial state (`started`: the heap model's
program-heap objects are the witness at its addresses, followed by the
stack and task `prepare_process_v2` made; the stack, frame and globals
encode the initial state), which is what remains of 18 and 19.

## The chain, after

| # | Structure | Established (after) |
|---|---|---|
| 1 | image range | trusted, narrowed: the bytes after the allocation header, up to the install size, are unchanged after the verdict (flash, written only by the install path; checksum and epoch bind the verdict bit); one derivation point per side for the byte slice |
| 2 | `Program` fields, table bounds, alignment, disjointness | **proved** (`image::read_layout`, Verus, both widths), on the install path (verifier) and at every run (core) |
| 3 | method records | **proved** (found and bounded by the reader; in place, never a copy) |
| 4 | `table_ok` | **proved** (part of the verdict) |
| 5 | typed views | trusted, narrowed: `image::cast_*` (four functions: a 2/4/word-aligned in-bounds subrange of a byte slice is the little-endian array of its elements) |
| 6-8 | builtin ids, values, objects | **proved** (`image::read`, `image_rel`), overlap-free (coverage bitmap) |
| 9-11 | `loaded_ok`, `accepts`, composition | **proved** (`image::check`: `ACCEPTED ==> image_ok`) |
| 12 | builtin classes | VeriFast (unchanged) |
| 13 | builtin roots | **proved** (`image::roots_ok`, part of `image_ok`); C++ check deleted |
| 14 | verdict record | trusted (unchanged), its meaning now stated: `Accepted::from_verdict` ensures `image_ok` of the current image bytes |
| 15 | the core's tables | **proved**: views of the same bytes at offsets the reader computes (`Program::from_image`) |
| 16 | abstract program, certificate, mode | **proved** from 14 (`choose`); the three `assume_new`s are gone; the mode is the token's (not the context's `unchecked`) |
| 17 | `prog_rel` | **proved** from 15, 16 and 18 |
| 18 | heap model's program-heap part | trusted, narrowed: `started` names it (the witness's objects at the witness's addresses; the permissions are disjoint because the reader checked the regions disjoint) |
| 19 | initial state | trusted (unchanged): `started` |
| 20 | mode | **proved** (from the token) |

## Costs

Run time: `toit_v2_run` reads about 20 words of the image header and
the records' header instead of the context's table pointers (which C++
read from the same header); measured in PROGRESS.md. Install time: the
conversion does what `from_vm` did plus the coverage bitmap (one bit
per image word: 1.2 KB for a 37 KB image on 32-bit words).

## The load record (2026-11-29)

The cost above was not negligible on the device: `toit_v2_run` called
`loader::load_accepted` at every process entry (two per RPC call), about
1.2 k instructions and 2.3 KB of code (`loader::build`, `image::x_layout`
and its helpers), which ran from flash on the classic ESP32 where the RPC
path already overflows the 32 KB flash cache: RPC calls became 26-37 %
slower (opentoit-sandbox-artifacts/device-regressions). In IRAM it took
the last of the IRAM reserve and still left RPC 15 % slower.

So the program is loaded once, when its process group is created, and
each process entry reads it back:

* `ProcessGroup::create`, once the verdict is final (the verifier ran
  or the flash verdict was taken), calls `V2MethodTable::prepare_load`,
  which fills the context fields that say what the core loads (the same
  function `Interpreter::run_v2` uses: the program allocation, the
  verdict word, the unchecked mode, the policy's verifier table) and calls
  `toit_v2_prepare`. That derives the image slice and the policy tables
  as `toit_v2_run` did before (the same derivation points) and calls the
  verified `loader::prepare`: `Recorded::untrusted` / `trusted_program`
  and `load_accepted` as before (or `load_unverified`), giving a
  `loader::LoadRecord`, which it writes into the group's record
  (`V2MethodTable::load_record`, `V2_LOAD_RECORD_WORDS` words, calloc'ed,
  freed with the table).
* `LoadRecord` holds a "stored" word, the key it was loaded from
  (`LoadKey`: those context fields) and the program. Its meaning is a
  Verus type invariant, established by its construction in `prepare`:
  a stored record holds a program with `load_ok` for its key (the
  program's image is the key's allocation after its header; for an
  accepted verdict `from_image` and the untrusted mode, for a trusted one
  `from_image` and the trusted mode).
* `toit_v2_run` reads the record back (one copy, `ptr::read`, if its
  stored word says it holds a program) and hands it to the verified
  `loader::recall`, which checks the record's key against the key of the
  entry's context and gives the program, with `load_ok` for the entry's
  key, and the run loop's token for an accepted or trusted verdict. Any
  mismatch, or no record, terminates the process before it runs an
  instruction (tests/ctest/v2-load-record-test.cc).

What is trusted, and how it compares. The record's meaning is proved
(the type invariant, at its construction); the load at group creation
rests on exactly the statements the per-entry load rested on
(`Recorded::untrusted`, the image derivation point); what is new is the
persistence between the group's creation and a process entry: that the
C++ hands back the record `toit_v2_prepare` wrote, unmodified, and that
the image and policy tables it describes do not change while the group
lives. That is a statement about C++ memory nobody writes (the record is
written once, by `toit_v2_prepare`, in the method table whose verdict
mark `verified_` the verdict record already rests on, and in the same
function, `ProcessGroup::create`); the image's immutability while the
program is loaded is the existing derivation point's; the policy tables
are static. It is weaker than the trusted statement between runs the
process theorem already uses (`theorem::resumed`: the scheduler restores
the whole machine state, stack and heap after collections), and it makes
explicit what that theorem's formulation already presupposes: one
program `p` for every run of a process (`process::scheduled`). The key
check makes the C++'s choice of record a checked fact rather than an
assumption (a record of another program, verdict, mode or policy is
refused).

Cost at an entry: the record check and one copy of the record (about 66
words) instead of the load; measured in PROGRESS.md ("The load record").
