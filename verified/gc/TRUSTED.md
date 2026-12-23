# Trusted base of the proved collector (verified/gc)

Everything the collector's proof relies on without proving it. The
machine-checked list of escape hatches is the crate's entries (`crate =
"gc"`) of `verified/TRUSTED.toml`, enforced by the repository's audit
(`verified/tools/trust_audit.toit`, `verified/check.sh --only audit`) and by
`check.sh --only audit` here (counts per file and kind, cross-checked with
`verus --no-cheating`). The in-place collector is linked into the VM with
TOIT_SANDBOX_RUST_GC (section 10). This file explains the contracts behind
the entries and the boundaries that are not escape hatches. The list must
only shrink.

## 0. On one page

| Kind | Items | Statement |
|---|---|---|
| Word size | `global size_of usize` (lib.rs, one per width) | the word is 8 bytes on 64-bit targets, 4 on 32-bit ones; Verus checks each declaration with a compile-time assertion for the target it verifies for; check.sh verifies both widths |
| vstd | `raw_ptr` axioms: `PointsTo`, `ptr_ref`, `ptr_mut_write`, the specifications of `<*mut T>::addr` and `<*mut T>::with_addr`, `PointsTo::is_disjoint`; `Map`, `Seq`, `Set` | Verus' own trusted base. The crate has no `assume_specification` of its own: unlike the core (`wrapping_add`), word pointers are `base.with_addr(base.addr() + i * W)`, with vstd's specifications, and the arithmetic is proved not to wrap |
| The page source (section 1) | `space::PageSource`: its contract | what every implementation must guarantee; the crate has none |
| The entry (section 2) | the preconditions of `statement::collect` | the heap is well formed and the caller hands over exactly the permissions it describes |
| Layout facts (section 4) | `layout.rs`: the sizes and reference slots of the VM's objects | the shared constants are proved equal to the core's (`bridge::lemma_layout_constants`; LAYOUT.toml checks those against the C++); the size rules the core does not have (string and byte array sizes, external objects, stacks) are checked against the C++ `HeapObject::size` by the differential test |
| The bridge's hypotheses (section 3) | the preconditions of `bridge::lemma_bridge` | the collector's heap represents the spec's (proved for the VM's layouts from a structural description, `lemma_rep_vm`), the roots include the state's, the core's heap invariant |
| The C++ root obligation (section 5) | `sandbox_gc_roots`: the root array and the finalizer nodes are every reference the C++ holds into the process heap | one statement about the C++ runtime (a CONTRACTS.toml `[[assumption]]`: approved; its sweep, evacuation and minor-collection amendments in force since 2026-12-19); checked empirically by `TOIT_SANDBOX_GC_VERIFY` (from-space checked and poisoned after every collection) |
| The finalizer pass (section 6) | the C++ acts on the verdicts; `weak_keys_maps`; the null object | the node array is what the C++ lists hold; the C++ unlinks, queues and frees as the verdicts say; weak-map keys are maps; `Ctx::null` is the program's null |
| The tail bound and stack shrinking (section 7) | `tail::tiled` when `Ctx::tail`; `Ctx::smin`; `stack_copy_equiv` | the C++ gives each from-space page's used words and they are tiled by objects and one-word fillers; `smin` only decides how much a stack shrinks (any value is safe); the core reads a shrunk stack as the same state (the existing CONTRACTS.toml assumption) |
| The VM's entry (section 10) | `entry::derive` (`external_body`, 16 `assume_new`): the crate's first derivation point (it also serves the sweeping and evacuating entries); `toit_gc_collect_inplace` and, in the hosts' sweeping and evacuating builds, `toit_gc_collect_sweep` and `toit_gc_collect_evacuate` (plain Rust forwarders, outside `verus!` for `no_mangle`) | the C++ hands over a heap satisfying `entry::entry_ok`, which is `icollect::collect_ip`'s precondition; what the C++ must do before and after the call (`sandbox_gc_roots`, `sandbox_gc_verdicts`, verified/CONTRACTS.toml; `sandbox_gc_sweep_verdicts` for a sweep or an evacuation, section 12) |
| The minor entry (section 11; in force since 2026-12-19) | `entry::derive_minor` (`external_body`, 27 `assume_new`), `toit_gc_collect_minor`: the minor collection's derivation point, linked only with CMake TOIT_SANDBOX_RUST_GC_GEN (hosts, default off; not the experimental device build TOIT_SANDBOX_RUST_GC_EXPERIMENT) | T1 (GENERATIONAL.md section 9): the C++ hands over young and old pages satisfying `entry::entry_minor_ok`; T2 `sandbox_gc_minor_verdicts` (verified/CONTRACTS.toml) |
| Not verified | `nopanic/` (C entry points for size measurements: `unsafe` extern calls, `assume_new` for the ghost arguments), `tests/` | measurement and tests only; nothing in the VM |

What is checked at run time instead of trusted: the from-space table (word
aligned, in the address space with room above each page, sorted, disjoint:
`space::check_ftab`), the capacity of the to-space tables (`2 * nf + 1`
entries) and the reservation; each failure returns a `GcError` before
anything is written (proved: the state is unchanged).

## 1. The page source (`space::PageSource`)

To-space pages come from the runtime's page allocator. The trait's contract
is the assumption on every implementation:

- `reserve(n)` returning true reserves `n` pages; `take(key)` requires a
  reserved page and returns a fresh page: its start address `s`, word-aligned
  with `s + pw * W < usize::MAX`, and the permissions of its `pw` words
  (keys `(key, k)`, nothing else) with the heap's provenance (`prov()`, the
  provenance of `Ctx::base`); `release` ends the reservation. `pw()` and
  `prov()` do not change.
- Fresh means: nothing else holds these words. The proof does not trust
  more than that: that a new page overlaps no page the collector holds
  (from-space or to-space) and no object outside from-space follows from
  the permissions it holds (`space::lemma_page_apart_all`,
  `lemma_page_apart_others`, through `PointsTo::is_disjoint`).
- The collector reserves `2 * nf + 1` pages before it writes anything and
  is proved to take at most that many (two consecutive closed pages hold more
  than a page's words: `cap_ok`); it takes one at a time, when the next copy
  does not fit below the last page's sentinel word.

The heap quota (docs/sandbox-guarantee.md clause 10, branch
proofs/heap-bound): no `PageSource` implementation is linked into the VM
(the VM links the in-place collector, which has no to-space: its entry
`entry::collect_inplace` is proved to keep at most the `nf` pages it had,
`tn == 0 || 1 <= tn <= nf`, so its reservation of pages is 0; the sweeping entry keeps the table's pages, so its reservation of pages is 0 as well). In a VM built with TOIT_SANDBOX_RUST_GC_EVACUATE the glue reserves pages before the call instead (the target pages of an evacuation, `SandboxRustCollector::add_targets`), and charges them to the heap's quota as this paragraph asks of a page source: each is admitted against the quota (and, with a floor configured, the floor's room less the start bytes; every process) and is on the heap's page list, counted by `Space::size`, until the collection ends (EVACUATE.md 9.8 (E0); in force since 2026-12-19). An
implementation for the copying collector must charge `reserve(n)` to the
heap's quota before it returns true (the collector then holds at most the
`nf` from-space pages plus the `2 * nf + 1` it reserved, of which it keeps
`w.pages <= 2 * nf + 1`, `collected_pages`); the trait's contract would
then need that clause, which it does not state today.

At M5 the implementation is an `external_body` wrapper of
`ObjectMemory::allocate_chunk` and `free_chunk`, whose reservation is
counted against the sandbox quota or a VM-wide reserve (the owner's decision
1 of the stage-1 README); a `take` that cannot deliver despite a successful
reservation must stop the VM in C++ (it would be a broken reservation, not
an out-of-memory condition the collector can report). The plan's
alternative, a collector that can abort mid-way leaving the heap unchanged,
was not chosen: undoing forwarding headers needs either the from-space to
be parseable or a log of the copied objects; the reservation keeps the
collector simple and its failure case trivial (nothing written).

## 2. The entry (`statement::collect`'s preconditions)

At M5 a derivation point establishes them, as `view::Heap::new` does for the
core (verified/core/TRUSTED.md section 1): the C++ hands over the process's
pages and the Rust side receives their permissions with a ghost description
of the heap. Until then they are the caller's obligations:

- `ctx_ok`: the words per page (`pw`, at least 2, at most 2^20) and the
  from-space page count (`nf`, at most 2^16) are in range; the ghost page
  starts `fss` are the table's contents (`ftab_ok`: the permissions of the
  table's `nf` words).
- `heap_ok`: the heap description is well formed. Every object agrees with
  its layout (`layout::obj_ok`: its words, a raw even header, raw words
  outside its reference slots) and its reference slots hold references to
  objects or raw words that are not from-space addresses (`slot_ok`). Every
  from-space object lies inside its page below the sentinel word, at the
  address its location gives, and from-space objects do not overlap. The
  objects outside from-space (the program heap) are at tagged addresses
  outside from-space, distinct from one another, and refer only to objects
  outside from-space (`prog_ref_ok`: the program heap is immutable and built
  before any process heap). At most 2^30 objects.
- `from_ok`: the permissions of every word of every from-space page, with
  the heap's provenance; each from-space object's words hold its abstract
  words under the old address map.
- `others_ok`: the header permissions of the objects outside from-space.
  No code reads them; they are ghost witnesses that a new page holds none of
  these objects. At M5 they come from the same derivation (the core's
  `HeapMem` has a permission for every object's header).
- `roots_in`: the root array's permissions; each root word holds its
  abstract value under the old address map, a valid slot value. Root
  completeness (every reference the C++ will later hand to the core is in a
  root the collector was given) is milestone M3's obligation, stated at the
  bridge (section 3).
- `ctab_ok`: the class table's permissions (`ncls` 16-bit entries, the
  program's class bits); `cls_ok` for every object: its class id is in the
  table, its ghost class bits are that entry, its ghost stack array word is
  the context's `sw` (`Stack::HEADER_SIZE / WORD_SIZE`, which C++ passes:
  10 or 14 words, larger in debug builds).
- The to-space tables' permissions (`tcap` words each).
- The page source's `pw()` and `prov()` agree with the context.

## 3. The bridge's hypotheses (`bridge::lemma_bridge`)

`lemma_bridge` shows that the collector's statement implies the core's
`gcbridge::collected` (the real definition, imported with the spec crate),
and `lemma_spec_collection` composes it with the core's
`gcbridge::lemma_collected` into a collection of the spec
(`toit_spec::v2::gc::collection`) represented by the core's heap model. Their
hypotheses, which the integration must discharge:

- `rep(s.heap, h, cb)`: the collector's heap represents the spec's heap:
  same ids; every reference a spec object holds (`obj_vals`) is in a
  reference slot of the collector's object; every word the core models
  (`view::is_word`) is the core's word of the object (`view::word_val`)
  under any address map. `lemma_rep_vm` proves it for the VM's layouts
  from `obj_struct` (each object's header encodes its class; an
  instance's fields, an array's length and elements, a double's or large
  integer's payload are its words in the core's encoding; a stack's
  references are in its object stack) and the core's `heap_model_ok`.
  `obj_struct` is what the entry derivation (M5) must give together with
  `heap_ok`.
- `heap_model_ok(s.heap, h.addr, cb)` and `ro <==> i < n0`: the core's heap
  invariant before the collection (`abs::heap_model_ok`, the program heap
  first).
- From-space is exactly the non-program heap (`from(h, i) <==> i >= n0`).
- `roots_cover(s, rv)`: the roots include the object stack, the globals and
  the running task (M3's completeness obligation).
- The program's roots and literals are program-heap constants
  (`gcbridge::ro_const`, as the core's `collected` asks).

Weak processing (M4): `lemma_spec_collection_fin` and
`lemma_spec_collection_core_fin` take the heap after the finalizer pass;
the spec state after weak processing is `fin_state` (the weak maps the
collector reset are `gc::reset_map`, every other object unchanged: a
cleared finalizer bit is not part of a spec object), proved `zapped` from
the state. Their extra hypotheses are in section 6. Instead of `rep` they
take `obj_struct` of every object (the VM's layout), from which they derive
`rep` of the heap after the pass.

## 4. Layout facts (`layout.rs`)

The collector reads object sizes and reference slots as the C++
`HeapObject::size` and `roots_do` compute them (the table in layout.rs).
Little-endian targets only (the string length half word's position in
word 1; layout.rs has no big-endian definitions, so such a build does not
compile). How each fact is tied to the VM:

- Class tags, the header's class id and tag fields, the array, instance,
  stack, byte array, double and large integer word offsets, the content
  offset of strings and byte arrays, the string sentinel, the external
  objects' last word, the instance size field of the class bits: proved
  equal to verified/core/src/layout.rs (`bridge::lemma_layout_constants`),
  which verified/LAYOUT.toml checks against the C++ headers for both word
  sizes.
- The size rules the core does not need (an internal string has a
  terminating zero byte, `align(content + length + 1)`; an internal byte
  array `align(content + length)`; external strings and byte arrays 4
  words; a stack `sw + length` with its array at `sw`): checked against the
  C++ on every object the differential test compares (tests/difftest.rs:
  the size and reference slots of the proved collector's copy and of the
  C++ prototype's copy must agree, on heaps of real programs, 64-bit and
  32-bit with 4 kB pages).
- The stack array word `sw` is a run-time parameter (`Ctx::sw`), as the
  core's `Runtime::array_word`.

## 5. The C++ root obligation (milestone M3)

What the Rust side proves about roots: the state's values survive
(`bridge::state_live`) when the root array starts with the running task and
the globals in order (`bridge::roots_core`) and the process heap holds the
running stack in the running task's stack object (`rep` of
`bridge::saved(s)`): the object stack is reached through the task, the
collector never needs it as roots (`bridge::lemma_roots_core_live`,
`lemma_spec_collection_core`). The core's state at a collection point has
nothing else: its registers are saved in the stack object's header and its
views are re-derived after every call that may collect (verified/core/
TRUSTED.md section 1).

What remains is one obligation on the C++ runtime, here in its originally
approved wording (the current text, with the sweep's, the evacuation's and the
minor collection's amendments, is `sandbox_gc_roots` in verified/CONTRACTS.toml):

> **sandbox_gc_roots** (C++ root completeness for the copying collector of
> sandboxed processes). At every collection of a sandboxed process's heap,
> the root array given to the collector holds, in this order: (1)
> `ObjectHeap::task_`, the running task; (2) the
> `program()->global_variables.length()` slots of
> `ObjectHeap::global_variables_`; (3) the slot of every `HeapRoot` in
> `ObjectHeap::external_roots_`; (4) `ObjectNotifier::object_` of every
> node of `ObjectHeap::object_notifiers_`; and the finalizer nodes are
> given with their kinds: (5) key and lambda of every node of
> `registered_callback_finalizers_` (`ToitFinalizerNode`,
> `WeakMapFinalizerNode`) and of `runnable_finalizers_`, (6) the key of
> every `VmFinalizerNode` of `registered_vm_finalizers_`. After the
> collection the C++ writes each root word back into its slot. Apart from
> these slots and the stack object of the running task (reached from
> (1)), the C++ runtime holds no reference into the process heap that it
> reads after the collection: the verified core keeps its state in that
> stack object; C++ primitives that fail with an allocation error are run
> again from the start after the collection, reading their arguments from
> the stack (`v2_primitive_failed`, `v2_allocate`, `toit_v2_grow_stack`
> re-reads `task()->stack()`); the message encoder and decoder hold heap
> references only within one encoding or decoding, which never collects
> (an allocation failure abandons the decoding); messages in transit and
> kept messages are malloc'ed buffers without heap references; the program
> heap and the process's `null_`, `true_object_`, `false_object_` are
> outside the process heap and refer to no process object; no other
> process, scheduler structure or external message handler holds a
> reference into the process heap.

Where the enumeration lives today: `ObjectHeap::iterate_roots` (1)-(4),
`ObjectHeap::iterate_finalization_roots` and the three finalizer lists
(5)-(6), src/heap.cc and src/heap_roots.cc. External roots are used by one
place (`toit_v2_allocate_exception`: the trace across the allocation of
the exception instance).

How it is checked empirically: `TOIT_SANDBOX_GC_VERIFY=1` (hosts only,
src/sandbox_gc.cc) makes every copying collection check, before from-space
is freed, that no slot of (1)-(6) and no reference slot of any object of
the new heap points into from-space, and then overwrites from-space with a
poison word, so that a reference the enumeration missed reads garbage
(and, under ASan, use-after-free once the pages are freed). Runs:
README, section M3.

## 6. The finalizer pass (milestone M4)

`statement::collect` takes the finalizer nodes as an array of four words
per node (kind, key, lambda, verdict): first the callback nodes (`ncb`:
the registered callback finalizers, kinds 0 Toit and 1 weak map, then the
queue, kinds 2 and 3), then the VM finalizers (kind 4), in the order of the
C++ lists. It proves, besides `collected` for the heap after the pass,
`fin::fin_done`: every node has its fate (`fin::fate`) and the heap after
the pass is the old one with the dead keys killed (`fin::changed_ok`). What
the C++ must do, and what the bridge assumes:

- The nodes are the C++ lists' nodes with their kinds (part of
  `sandbox_gc_roots`, section 5: the node keys and lambdas are roots
  through the node array, not the root array).
- The C++ acts on the verdicts: KEEP writes the key and lambda words back
  into the node; QUEUE (a registered Toit finalizer whose key died: the
  collector has cleared the key's finalizer bit and nulled the key word)
  moves the node to the queue with the key and lambda words; DELETE unlinks
  and deletes the node (for a dead weak map the collector has already
  reset the map and cleared its bit); FREE (a VM finalizer whose key died
  with its bit set) frees the key's external memory
  (`VmFinalizerNode::free_external_memory`) and deletes the node. The
  collector decides; the freeing and the list surgery are C++.
- `Ctx::null` is the address of the program's null object, `Ctx::nullid`
  its id; the bridge assumes `null2(ap) == Value::Obj(nullid)` (the spec's
  null is the program's first root).
- `bridge::weak_keys_maps`: the key of every callback node other than a
  registered Toit finalizer, if in from-space, is a map (`gc::is_map`).
  `add_finalizer` (src/primitive_core.cc) registers a weak-map node only
  for an instance of the map class outside the program heap; a queued
  Toit finalizer's key is null (`ToitFinalizerNode::weak_processing`), so
  not in from-space. `is_map`'s other conditions (not the task class, at
  least four fields) are the verifier's `check_builtin_classes`.

**Live weak maps** (`weak.rs`): before the trace the index and backing of
each weak-map node's key (an active-bit instance of `Ctx::map_cid` with at
least four fields) are moved into the node's words 4 and 5; after the main
scan each surviving map's backing array (its list, of `Ctx::list_cid`, and
the list's array, both uncopied) has every odd element that is an
uncopied from-space object not of `Ctx::tomb_cid` nulled, and its fields go
back (encoded for its copy's place: `weak::copy_scanned`); a dead map is
reset. A zapped live map's node gets verdict QUEUE with its key kept (the
C++ moves it to the queue). The statement names the hidden heap and the
heap after this pass (`weak::hide_ok`, `weak::weak_ok`); a key treated as
dead is one the strong roots don't reach in the heap after the weak pass.
The converse, that every such key is treated as dead, is not part of the
statement (`fin::fin_done`): it is the code's behaviour, tested. What the
pass adds to the trusted inputs:

- `weak::keys_ok`: the callback nodes' keys in from-space are distinct
  instances (`add_finalizer` refuses a key whose finalizer bit is set and
  takes only instances; a queued Toit finalizer's key is null).
- `Ctx::map_cid`, `list_cid`, `tomb_cid`, `large_cid` are the program's
  map, list, tombstone and large-array (`LargeArray_`) classes, `map_cid !=
  list_cid`; the bridge assumes `bridge::cids_ok` (list, tombstone and
  large-array ids are the spec's builtins `LIST_CLASS`, `TOMBSTONE_CLASS`,
  `LARGE_ARRAY_CLASS`; the map class enters through `weak_keys_maps`).
  `large_cid != map_cid` is checked at run time, not assumed (a large array
  that were also a weak map is traced strongly).

**Large weak maps** (`itrace.rs`, `weak_large`; the in-place collector).
A map with more entries than one array holds (more than
`LargeArray_.ARRAYLET-SIZE` = 500 slots, about 250 entries) has a backing
list whose array (field 0, word 1) is a `LargeArray_` instance: field 0
(word 1) its size, field 1 (word 2) the vector, an `Array_` whose elements
are the arraylets, each an `Array_` of keys and values (key, value, key,
value ...; lib/core/collections.toit). The map's index (field 2, word 3)
and backing (field 3, word 4) are its weak references, hidden during the
main marking; the list, the large array, the vector and the arraylets are
ordinary objects, marked only if something else reaches them. The weak
pass, for a live hidden map whose list's array is a from-space instance of
`large_cid` (not `map_cid`) with at least two fields and whose vector is a
from-space array, walks the vector once and zaps each element that is a
from-space array as it zaps a plain backing array (`zap_ip`: odd elements
that are unmarked from-space objects other than tombstones become null;
a marked arraylet is black and has no such element). Nothing else is
followed: a vector that holds the large array, itself or an arraylet twice
is walked once (`zap_dead_values_in_backing` in src/heap_roots.cc does the
same; tests/weak-map-cyclic-backing-test.toit), and the walk ends after the
vector's length (loop bound read from the vector, which the pass changes
only in its value slots). The weak pass's relation (`weak::wchanged`)
admits a zapped array that is the backing's array (`weak::backing`) or an
arraylet of it (`weak::arraylet`, `in_vec`); the bridge
(`bridge::lemma_backing`) shows each is the spec's `backing_array`, whose
large-array case (`inst_field` of `LARGE_ARRAY_CLASS`, the vector
containing the arraylet) predates this collector. The copying collector
(`weak.rs`, not linked into the VM) still traces a large-array backing
strongly (allowed by `zapped`).

## 7. The tail bound and stack shrinking

**Tail bound** (`tail.rs`). With `Ctx::tail` the collection first walks
every from-space page from offset 0 to its used words (`Ctx::fused`, one
word per page) and takes the largest object `mx`; it then reserves
`min(2 nf + 1, floor(nf * pw / (pw - mx)) + 1)` pages and is proved never to
take more (every closed page holds at least `pw - mx` words). Trusted:
`tail::tiled`, part of the entry derivation: the objects (and the C++
one-word fillers a stack shrunk in place leaves) tile each page up to its
used words. The C++ knows them: they are the previous collection's
`tused` table, the allocation top for the page being allocated in. If
`tiled` were false the bound could be exceeded mid-collection, so it is
not a mere hint; without `Ctx::tail` the reservation is `2 nf + 1` and
needs nothing.

**Stack shrinking** (`shrink.rs`). After the copy and the finalizer pass
every copied stack is shrunk in place by the C++ rule
(`Stack::shrink_v2_for_gc`, `shrink_stacks()`): records stay, the object
stack moves down by `d`, length and top drop by `d`, one-word fillers fill
the `d` words given up. `collected` says the copies' words are
`shrink::cimg`'s. `Ctx::smin` (the C++ passes `2 *
global_max_stack_height + RESERVED_STACK_FOR_CALLS + V2_FRAME_WORDS +
V2_STACK_RESERVE`) only sets how much is taken; any value is safe for the
statement. What the core needs, that the shrunk stack is the same state
for it, is `stack_copy_equiv` (verified/CONTRACTS.toml), already an
assumption for stack growth: the collector proves its premise
`same_abstraction` for every shrunk copy (`lemma_same_abstraction`: same
record top, records equal, the object stack equal counted from the end,
the other header words equal) and relies on it; it discharges nothing new.
The spec and the bridge are unaffected (the core models no stack word but
the header).

## 8. The in-place collector's mark phase (`mark.rs`, round 4)

`mark::mark` reads the heap and writes only the mark bitmap; its
statement (`mark_done`) says the bits are exactly the start words of the
from-space objects the roots reach. What it takes on trust, beyond the
copying collector's entry facts it shares (`ctx_ok`, `fpages_ok`,
`ftab_ok`, `ctab_ok`, `heap_ok`, `from_ok`, `roots_in`):

- **The bitmap description** (`MCtx`, `mctx_ok`, `mtab_ok`, `mperm`): a
  table of `nf` words, the address of each from-space page's mark bits
  (the C++ passes `GcMetadata::mark_bits_for(page start)`), `pw / 32`
  32-bit words per page (`pw % 32 == 0`: 4 kB pages), and the permission
  of each such word. The permissions being distinct objects says the words
  are distinct from each other and from every heap, root and table word
  (one location cannot be handed out twice). Their values are not
  trusted: `mark` clears them first.
- **Exclusivity**, the obligation of the caller (the C++ entry, at
  integration): for the duration of the call no other thread reads or
  writes the heap's pages, its root slots, its finalizer nodes, or the mark
  words (and, from stage 1b, the line words) that cover the heap's pages.
  Today's runtime gives this as follows (checked in the sources; host and
  ESP32 builds alike):
  - a collection runs on one thread under the heap's lock
    (`ObjectHeap::gc`), with the process not running (the calling process
    itself, or a target the scheduler suspended: `Scheduler::gc`,
    `claim_gc_target`); other code that reads a heap's pages takes the
    same lock (`ObjectHeap::iterate_chunks`);
  - collections are **not** serialized across processes: two scheduler
    threads (two cores) may collect two heaps at once, each under its own
    heap lock. The GC metadata is one boot-time allocation
    (`GcMetadata::initialize`) indexed by address, and every collector
    writes only the metadata of its own chunks (`clear_mark_bits_for_chunk`,
    marking, `calculate_object_destinations`, `CompactingVisitor::
    chunk_start`'s sentinel bit, `mark_stack_overflow`); pages are 4 kB
    aligned, so a page's mark words (32 heap words each) and line words
    never share a word with another page's;
  - no access crosses a page. Round 4 suspected one: the generational
    collector's `GcMetadata::is_grey(object)` reads the mark bit of
    `object + W`, and gc_metadata.h said that "if a chunk ends with a
    one-word object" this bit could be the next chunk's. Analysed at
    integration (round 6), that case cannot arise: `is_grey`'s only caller,
    `scan_overflow_card` (object_memory.cc, the mark-stack overflow rescan),
    stops at the chunk-end sentinel before calling it, and every chunk
    keeps its sentinel inside it: an old-space chunk's last word
    (`OldSpace::use_whole_chunk` writes it at `end - W`, the free-list
    regions end at `usable_end`, the sweep repairs it), a new-space or
    copying-mode chunk's at the allocation top, which `try_allocate` keeps
    below the end (the in-place collector's glue checks `tused < pw` and
    writes it there). So an object starts at most at `sentinel - W`, the bit
    read is at most the sentinel's, in the same chunk, and since pages are
    `TOIT_PAGE_SIZE`-aligned and a mark word covers 32 heap words the mark
    word read is the chunk's too. The other look-ahead of the generational
    collector, `mark_all`'s unaligned word write, already stays within the
    page's mark bytes (its `granule` test, gc_metadata.h), and the
    compactor's end marker is the chunk's own last bit (`CompactingVisitor::
    chunk_start`). No data race with a sandbox collection on the other
    core; the gc_metadata.h comment is corrected;
  - freed pages: the in-place collector clears a page's mark bits before
    it frees it (and `ObjectMemory::allocate_chunk` clears them for the
    next owner anyway).
- **Device coverage** (why the bitmap costs no reserve): on the ESP32
  `ObjectMemory::allocate_chunk` takes only pages inside the metadata's
  range (`GcMetadata::contains_chunk`, up to 50 retries), and the range
  is the internal heap's (`OS::get_heap_memory_range`) minus a low part
  used only by malloc (`internal_ram_metadata_prefix`). So every heap
  page, a sandbox's included, has its mark words and line words from
  boot: about 8 % of the covered range in all (mark bits 1/32, line words
  1/32 on 32-bit, remembered set and starts 1/128 each, overflow bits,
  page types), 12 KiB for 148 KB covered and 16 KiB for 200 KB (the sizes
  the prefix rule aims at; more if the range is larger), of which the mark
  bits and line words the in-place collector uses are 6.25 % of the
  range. Derived from the code; not measured on a classic ESP32 (no such
  board is on the test rig I may use).

**Update and slide** (`update.rs`, `slide.rs`, stage 1b). New inputs, of
the same kind as the bitmap's: the line words' description (`dest::LCtx`,
`lctx_ok`, `ltab_ok`, `lshape`: a table of each page's line-word address,
`pw / 32` words per page, the C++'s `GcMetadata::cumulative_mark_bits_for
(page start)`, and their permissions) and the `tused` table (`nf` words,
the C++'s new top of each page). The exclusivity obligation above covers
the line words as it covers the mark words: same allocation, same
per-page slicing (one line word per 32 heap words, so a page's line words
never share a word with another page's), written only by the collection
of the heap that owns the page. Until the placement branch lands, the
phases take the placement as hypotheses (`dest::placed`: `place_ok`,
`fbits_ok`, `lines_ok`); these are not trusted facts but the placement
phase's postcondition, to be proved there (`places.rs`), so the final
in-place collector has no hypothesis beyond the trusted inputs listed
here.

**Placement** (`places.rs`, stage 1b). `places::places` proves `dest::placed`
from `mark_done` and the inputs above; the line words may hold anything
before the call (they must be initialized: `lshape`), the placement writes
the line word of every line that has a live object and the bitmap's
remaining bits, and reads the heap only. One new input, a precondition on
what the caller hands in, checked by an executable function
(`places::check_pages_high`, proved to establish it): **`pages_high`**,
every from-space page starts at an address of at least `32 * W` bytes.
Why it is needed: the line word of a line is its first object's destination
address less `W` times the live words of the line before that object
(the tail of an object that starts in an earlier line, at most 31 words);
`dest::lines_ok` states the equation in integers, so the line word must not
be negative. Heap pages are never in the lowest 256 bytes of the address
space (the null page; on the ESP32 the lowest internal RAM address is
0x3ffa0000 or above), and the check fails the collection otherwise. The
page order of the placement is the table's order (`ftab`), as in the C++
(chunk list order); the proof does not need the table sorted.

## 9. The in-place collector's entry (`icollect::collect_ip`)

`collect_ip` is the whole in-place collection. Its preconditions are the
copying collector's entry facts minus the page source and the to-space
tables, plus the in-place inputs:

- shared with `statement::collect` (sections 2, 5, 6): `ctx_ok`,
  `ftab_ok`, `ctab_ok`, `heap_ok`, `others_ok` (used by the shared
  `weak::hide_maps`), `from_ok`, `roots_in`, `keys_ok`, `map_cid !=
  list_cid`, the node array (`nodes_mem`, `node_in`, kinds, slots); the
  completeness of the root and node arrays (section 5) is the same C++
  obligation;
- the bitmap and line-word tables and their permissions (section 8,
  `mctx_ok`, `mtab_ok`, `mperm`, `lctx_ok`, `ltab_ok`, `lshape`) and the
  exclusivity obligation of section 8;
- the `tused` table (`nf` words, the new top of each page) and `nf >= 1`;
- `pages_high` is not a precondition: `collect_ip` checks it
  (`places::check_pages_high`) and returns `None` with nothing changed if a
  page starts below `32 * W` bytes (never on a device or host).

Its statement (`icollect::ip_done`) is the copying collector's `Ok` case
with the in-place state (`inplace::ip_st`) and the in-place pages
(`inplace::ip_pages`) for `collected`'s pages part; the bridge theorem
(`bridge::lemma_spec_collection_core_ip_w`) has exactly the copying
collector's hypotheses about the core's state. The bridge's other
theorems now need `collected_objs` only (section 3's hypotheses are
otherwise unchanged).

## 10. The VM's entry (`entry.rs`, TOIT_SANDBOX_RUST_GC)

With the CMake option TOIT_SANDBOX_RUST_GC (hosts; default off; the
environment then selects it per run: `TOIT_SANDBOX_GC=rust-inplace` for
untrusted processes, `rust-inplace-all` for every format-2 process, a test)
or Kconfig TOIT_SANDBOX_RUST_GC (devices; default n, depends on
TOIT_SANDBOX; then every untrusted process), the heap of an untrusted
process has the copying mode's shape and every collection of it is one
call of the C function `toit_gc_collect_inplace` (entry.rs) or, in a VM
built with TOIT_SANDBOX_RUST_GC_SWEEP, of `toit_gc_collect_sweep`, or,
with TOIT_SANDBOX_RUST_GC_EVACUATE, of `toit_gc_collect_evacuate`, from
`SandboxRustCollector::collect` (src/sandbox_gc.cc), as the policy decides
(`TwoSpaceHeap::rust_sweep_decide`; section 12). Trusted processes keep
the generational collector. Without the option the crate is not built
(the VM's Rust library takes it as the optional dependency of its feature
`sandbox-gc`, verified/vmverify/staticlib).

**The derivation point.** `entry::derive` is the crate's one trusted
function (`external_body`; its body is 16 `assume_new`, verified/
TRUSTED.toml). Its postcondition: the contexts' executable fields are the
C++'s arguments, and `entry::entry_ok` holds, which is `icollect::
collect_ip`'s precondition word for word (Verus checks that: the verified
`entry::collect_inplace` calls `collect_ip` with what `derive` returns). Its
clauses, with the C++ that establishes each (src/sandbox_gc.cc unless
noted):

- **E1, the heap.** `ctx_ok`, `ftab_ok`, `ctab_ok`, `heap_ok`, `others_ok`,
  `from_ok` (sections 2 and 9): `ftab` is the heap's pages
  (`SemiSpace::chunk_list_` after `flush`), sorted by address (insertion
  sort; `check_ftab` checks it at run time and the call returns 0 with
  nothing written otherwise, and the glue then stops the VM), each of
  `TOIT_PAGE_SIZE` bytes (checked, `pw = TOIT_PAGE_SIZE / WORD_SIZE`); the
  heap is well formed between collections (the C++ heap invariant, as for
  the copying collector; in a VM built with TOIT_SANDBOX_RUST_GC_SWEEP the
  pages kept by a sweep also hold one-word fillers,
  `FreeListRegion::single_free_word_header()`, between and before objects
  below their tops, which every C++ heap walker accepts; the collector
  reads no word outside an object: `from_ok` constrains object words only,
  and trace, places, update and slide go by mark bits; the pages the glue
  adds before an evacuating collection are heap pages of the table like
  any other (E1-E3), whatever their contents: the collector reads no word
  of a page that holds no object); `ctab` is `program->class_bits`, `sw` is
  `Stack::v2_array_word()`, `null` the program's null object, `smin` the
  C++ shrink room (the sweeping and evacuating entries pass `usize::MAX`
  themselves: no stack shrinks), `map_cid`, `list_cid`, `tomb_cid`, `large_cid` the
  program's classes (map, list, tombstone, `LargeArray_`);
  `base` is the first page's address: the collector forms page addresses
  from it with `with_addr`, so its provenance stands for every page's (an
  FFI pointer: the Rust compiler cannot see where it came from);
- **E2, the roots.** `roots_in`, `rv.len() == rlen`: the root array is
  the values of every slot `ObjectHeap::iterate_roots` visits, in its order
  (task, globals, external roots, object notifiers): the assumption
  **`sandbox_gc_roots`** (verified/CONTRACTS.toml; section 5 has the
  argument);
- **E3, the side tables and exclusivity.** `mctx_ok`, `mtab_ok`, `mperm`,
  `lctx_ok`, `ltab_ok`, `lshape` (section 8): `mtab[i] = GcMetadata::
  mark_bits_for(page i)`, `ltab[i] = GcMetadata::cumulative_mark_bits_for
  (page i)`, `mbase`/`lbase` the first of them (their provenance); the
  metadata covers every heap page from boot (section 8, device coverage;
  on hosts the `Chunk` constructor's `GcMetadata::contains_chunk`); the permissions being
  distinct says these words are distinct from each other and from the
  heap, root, node and table words. **Exclusivity**: for the duration of
  the call nothing else reads or writes the pages, the root slots, the
  nodes, the tables or these metadata words: the collection runs inside
  `TwoSpaceHeap::collect` under the heap's lock with the process not
  running, and collections of other heaps on the other core touch only
  their own chunks' metadata (section 8, including the `is_grey`
  analysis);
- **E4, the finalizer nodes.** `keys_ok`, `map_cid != list_cid`, the kinds,
  `slot_ok` of keys and lambdas, `nodes_mem`, `node_in` (sections 6 and 9):
  the node array is `ObjectHeap::rust_gc_fill_nodes` (src/heap.cc): six
  words per node of the three lists (kind, key, lambda, verdict word
  KEEP, two zero words), the registered callback finalizers, then the queue,
  then the VM finalizers, `ncb` the first two lists' length; completeness
  is part of `sandbox_gc_roots`;
- **E5, the new tops.** `nf >= 1` (a heap without pages is not collected:
  the glue gives it its first page), the `tused` table (`nf` words).

**What the C++ does with the results**, the assumption
**`sandbox_gc_verdicts`** (verified/CONTRACTS.toml): it writes every root
value back into its slot; acts on each node's verdict
(`ObjectHeap::rust_gc_apply_verdicts`: KEEP writes key and lambda back,
QUEUE also moves a registered node to the end of the queue, DELETE unlinks
and deletes, FREE frees the key's external block with the address and
size read before the call, since the collection overwrites the dead key,
then deletes; any other value stops the VM); keeps the first `tn` pages in
table order, writes a sentinel at each one's new top (checked to be below
the page's last word), and, if `tn < nf` and `keep_spare_page` says so,
keeps page `tn` as an empty page (a sentinel at its start, the allocation
top there, the previous page's tail closed: the free space after a
collection is then a whole page, as the generational collector's new
space, which a stack that must grow at the sandbox heap floor needs);
sets the allocation top and the closed pages' byte count, clears every
page's mark bits and frees the other chunks. The statement allows the spare
page without a change: `slide::tops_ok` and `inplace::ip_pages` say page
`tn` and the later ones hold no object of the heap after the collection,
so what the glue does with them (free, or keep one empty with a sentinel at
its start) changes no object. After a sweep (`toit_gc_collect_sweep`) what the C++
does with the results is the assumption `sandbox_gc_sweep_verdicts`
instead, and after an evacuation (`toit_gc_collect_evacuate`) its
extension (section 12).

**Checked at run time** (hosts, `TOIT_SANDBOX_GC_VERIFY=1`): after every
collection every reference slot of the runtime (roots, finalizer nodes)
and of every object of the kept pages must be the start of an object
below its page's new top (the starts recorded in the mark bits), and the
rest of every page is then overwritten with a poison word.

**Model-checked** (ESBMC 8.6, bounded, LP64 and ILP32, the VM's code
extracted from src/; a mutant per property group). The verdicts
(`rust_gc_node_count_of`, `rust_gc_fill_nodes_of`,
`rust_gc_apply_verdicts_of`; jobs `gc-nodes*`, `verified/cxx/harness/
gc_nodes.cc`, branch proofs/verdict-apply-main): lists of up to 2
registered, 2 queued and 2 VM nodes (count and array), 1/1/1 and 2/1/1
(acting on the verdicts). The page half (`TwoSpaceHeap::collect` with
`SandboxRustCollector::collect`; jobs `gc-rebuild-empty`, `gc-rebuild`,
`gc-rebuild-two`, each also in the ESP32 configuration and in the
devices' struct layout; `verified/cxx/harness/gc_rebuild.cc`,
branch proofs/gc-page-rebuild): heaps of exactly
0, 1 and 2 pages in any list order with any allocation window, one root,
one VM node, any table capacity and growth failure, any policy, pool,
spare-page and reopen setting, any return value and new tops of the
collector: E1, E3 and E5 as above (every page once in address order, its
own mark and line words, zeroed `tused`, the allocation page flushed), E2's
order, and everything this section says the C++ does after the call with
the roots and the pages (the verdicts applied once), the accounting the
heap-quota jobs assume of a collection (`Space::size` is the kept pages,
at least one and at most `nf`; the used bytes are the live bytes; no other
counter, limit or old-space page changed), no pointer left into a freed
page, a skipped collection unchanged and reported, and the VM stopped only
for a refused table (before any change) or a page used to its last word.
Reviewed: larger heaps, more roots and nodes, the program's tables and
constants (E1's `ctab` to `large_cid`, read directly), the verify mode and
the diagnostics.

**Memory**: the glue's tables, `5 nf + 2 nroots + 6 max(nn, 1) + 2 nvm` words
(a 64 kB heap of 4 kB pages: 80 words, plus two per root, the globals
included, and eight per finalizer node), belong to the heap
(`TwoSpaceHeap::rust_gc_tables_`): kept from one collection to the next and
grown, with room for 16 more roots and 4 more nodes, when a page is added,
so a collection normally allocates nothing. A collection whose tables must
grow and can't is skipped before anything is written: the heap is unchanged
and the allocation that asked for it fails with OUT_OF_MEMORY
(tests/sandbox/rust-gc/table-oom-test.toit); a page whose tables can't grow
is not added. Nothing in the glue stops the VM for want of memory.

## 11. The minor collection's entry (`entry.rs`, TOIT_SANDBOX_RUST_GC_GEN)

**In force since 2026-12-19 by independent review** (the owner's decision
of 2026-12-19: trusted texts go into force after an independent critical
review instead of his approval; the reports are named in GENERATIONAL.md
section 9). It applies to a VM built with CMake TOIT_SANDBOX_RUST_GC_GEN
(hosts only, default off); the experimental device build (Kconfig
TOIT_SANDBOX_RUST_GC_EXPERIMENT, default off) is outside its scope. It is
the integration of the generational minor collection (GENERATIONAL.md
sections 9, 15 and 17), with aging (`TOIT_SANDBOX_GC_AGE_PCT`), the split rule
(`TOIT_SANDBOX_GC_SPLIT`) and the combined modes (`rust-minor-sweep[-all]`,
`rust-minor-evacuate[-all]`,
GENSWEEP.md 7.1) as T1 and T2 state them.

| Kind | Items | Statement |
|---|---|---|
| The minor entry | `entry::derive_minor` (`external_body`, 27 `assume_new`): the crate's second derivation point; `toit_gc_collect_minor` (a plain Rust forwarder, outside `verus!` for `no_mangle`) | T1 of GENERATIONAL.md section 9, clauses E1-E9, word for word in the doc comment of `derive_minor`; formally `entry::entry_minor_ok`. Two cases: untrusted heaps (E7 rests on the named hypothesis H-CARDS-U, whose primitive part is `[prim_cards]`) and trusted heaps (also H-ROOTS-T, E1-E5 for trusted heaps, and H-CARDS-T) |
| After a minor | `sandbox_gc_minor_verdicts` (T2 of GENERATIONAL.md section 9; verified/CONTRACTS.toml) | what the C++ does with the results, and the policy obligation (no minor collection while an old page holds an object allocated after the last collection that ran) |

**The derivation point.** `entry::derive_minor`'s postcondition: the
contexts' executable fields are the C++'s arguments (young pages as
`derive`'s, the old-space tables `otab`, `oused`, `cdtab`, their length
`no`, the card bytes' provenance `cbase`), and `entry::entry_minor_ok`
holds. `entry::collect_minor` (verified) then
1. checks the old-space tables at run time (`gentry::check_octx`: at most
   2^16 old pages, cards dividing a page, each page start word-aligned with
   a page of room above it, its used words below its last word, its card
   bytes' range without overflow): `octx_ok`, which the derivation
   therefore does not claim (it claims only the tables' lengths,
   `octx_shape`); on a failure it returns 0 having written nothing. It
   does not check that `cdtab[p]` is page `p`'s card byte, nor that the
   card bytes exist (T1's E6 says what backs those);
2. dirties the running stack's card when the running stack is on an old
   page (`grun::mark_running`, at `(run_p, run_o)`; `cdtab[run_p]` read from
   the table): E7 is derived as `grun::rs_ok_but` for the running stack
   `x`, and `grun::lemma_rs_running` turns it into `rs_ok`;
3. calls `gmin::minor_collect` with what the derivation gave: Verus checks
   that `entry_minor_ok`, `check_octx`'s and `mark_running`'s
   postconditions are its precondition;
4. returns `tn` (`1 <= tn <= nf`, proved from `minor_done`'s `ip_pages`) on
   `MINOR_DONE`, `usize::MAX` on `MINOR_FULL`, 0 on `MINOR_BAD`.

**The clauses and their backing**: T1 in GENERATIONAL.md section 9 tags
each clause as checked at run time, proved, model-checked (the glue jobs
`gen-glue-*`, section 16.2), VeriFast, reviewed, or assumed (the named
hypotheses H-ROOTS-T of E1-E5, H-CARDS-U and H-CARDS-T of E7). In short:
E1-E5 as section 10 over the young pages, approved for untrusted heaps
only (sections 5 and 10); for trusted heaps they are the named hypothesis
H-ROOTS-T (root completeness, well-formedness between collections,
exclusivity: not proved, not argued beyond the untrusted case; evidence:
the verify mode's whole-heap checks after every collection); E6's table
contents and order are model-checked (`gen-glue-old-tables`,
`gen-glue-relink`, `gen-glue-split`), its layout checked (`check_octx`, the
old-prefix check), "no object beyond an old page's used
words" checked by `collect_minor`'s refusal (`rust_gen_minor_allowed`) and
model-checked for a skipped full collection (`gen-glue-skipped`), the
tiling a theorem at the last collection plus reviewed facts (sizes do not
change in place; the header's finalizer bit and other bits that do change
are not read by the tiling or the card scan); E7 proved for the verified
core's stores, `[prim_cards]` for the 150 primitives of the untrusted set
(under `covered`, ESBMC parts bounded), the VM's other stores reviewed
(H-CARDS-U), and for trusted heaps also H-CARDS-T (the trusted-only
primitives and services, the program heap: not proved; the
default C++ collector relies on the same cards, and the verify mode checks
the invariant before every minor collection in the tests).

**Verify mode** (hosts, `TOIT_SANDBOX_GC_VERIFY=1`; a test aid, not a
check of the trusted base in production): before a minor collection the
remembered-set invariant itself (every old object but the running stack
with a young reference in a reference slot has a dirty header card; a
violation stops the VM naming the object's class and the slot) and the old
pages' tiling; after it every reference slot of the runtime and of every
object on every page (old and kept young) must be the start of an object
below its page's used words, a reference into a freed young page is
reported as dangling, and a reachability walk from the roots checks every
object it reaches; after a minor collection with the split rule also the page
list, the promoted pages' records and card bytes, and the invariant for the
page kept young (`verify_minor_split`).

## 12. The sweeping and evacuating entries (TOIT_SANDBOX_RUST_GC_SWEEP, _EVACUATE)

**In force since 2026-12-19 by independent review** (reports under
`opentoit-sandbox-artifacts/`: `trusted-review-sweep/`,
`trusted-review-evacuate/`, `review-consolidated-3/`,
`review-pending-edits/`, `review-in-force/`). With CMake TOIT_SANDBOX_RUST_GC_SWEEP (hosts
only, default off) a full collection of a heap the proved collector
collects is, as `TwoSpaceHeap::rust_sweep_decide` decides, a compaction
(`toit_gc_collect_inplace`, section 10) or a sweep
(`toit_gc_collect_sweep`); with TOIT_SANDBOX_RUST_GC_EVACUATE (which needs
the sweep) also an evacuation (`toit_gc_collect_evacuate`). The experimental
device build (Kconfig TOIT_SANDBOX_RUST_GC_EXPERIMENT) is outside this
section's scope.

| Kind | Items | Statement |
|---|---|---|
| The entries | `entry::collect_sweep`, `entry::collect_evacuate` (verified; they call `entry::derive` with `smin = usize::MAX`), the forwarders `toit_gc_collect_sweep`, `toit_gc_collect_evacuate` (plain Rust items, verified/TRUSTED.toml) | no new derivation point: `entry::derive`'s E1-E5 (section 10, with the sweep's and the evacuation's scope changes there) |
| After a sweep | `sandbox_gc_sweep_verdicts` (verified/CONTRACTS.toml; full text SWEEP.md 6.1, clauses S1-S6) | what the C++ does with a sweep's results: the roots and verdicts as for `sandbox_gc_verdicts`, the pages with a non-zero new top kept with their fillers, at most one page of top 0 kept, the others freed, the waste recorded for the policy |
| After an evacuation | the extension of `sandbox_gc_sweep_verdicts` (EVACUATE.md 9.8: (E0) and the deltas to S1-S6) | the target pages the glue adds before the call (`SandboxRustCollector::add_targets`, admitted against the quota and, with a floor configured, the floor's room less the start bytes), and what it does with the pages after it |
| The heap quota | H-GC-R's evacuating variant (EVACUATE.md 9.8 scope change 5 (a); the stub in `verified/cxx/harness/heap_quota_rust.cc`) | an evacuation may keep a page it added, within the quota (`kept <= N \|\| (M > 0 && kept + E <= M)`) |

Backing, in short (the texts tag each clause): the collections are proved
to be spec collections (`sweepst::collect_sw`'s `sw_done` with
`swbridge::lemma_sw_spec`, `evst::collect_ev`'s `ev_done` with
`evbridge2::lemma_ev_spec`); the glue is model-checked, bounded
(`gc-rebuild-sweep*`, `gc-rebuild-evac*`, slow tier: small heaps, the
bounds named in SWEEP.md 6.1 and EVACUATE.md 9.8) and reviewed beyond
them; the policy is
model-checked (`gc-sweep-tails`; the policy groups of `gc-rebuild-sweep*`;
the bound rule's properties, with the system process's exception, by the
fast tier only, SWEEP.md 6.1 (d); "no evacuation right after a refused
page": no verdict) and measured.
