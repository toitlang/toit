# Trusted base of the proved collector (verified/gc)

A sentence tagged `[after gc/scavenger-fixes]` was written before that
branch was merged; it is true for the merged code and changes when the
minor collection is proved to be a spec collection (docs/sandbox-guarantee.md
section 2.8, U2).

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
| The C++ root obligation (section 5) | `sandbox_gc_roots`: the root array and the finalizer nodes are every reference the C++ holds into the process heap | one statement about the C++ runtime (a CONTRACTS.toml `[[assumption]]`: approved; the sweep's and minor collection's wording rewritten for the code of 2026-12-26); tested by `TOIT_SANDBOX_GC_VERIFY` (after every collection every root and every reference slot of a kept object is an object start on a kept page; nothing is poisoned) |
| The finalizer pass (section 6) | the C++ acts on the verdicts; `weak_keys_maps`; the null object | the node array is what the C++ lists hold; the C++ unlinks, queues and frees as the verdicts say; weak-map keys are maps; `Ctx::null` is the program's null |
| The tail bound and stack shrinking (section 7) | `tail::tiled` when `Ctx::tail`; `Ctx::smin`; `stack_copy_equiv` | the C++ gives each from-space page's used words and they are tiled by objects and one-word fillers; `smin` only decides how much a stack shrinks (any value is safe); the core reads a shrunk stack as the same state (the existing CONTRACTS.toml assumption) |
| The VM's entry (section 10) | `entry::derive` (`external_body`, 18 `assume_new`): the crate's first derivation point, for both full collections; `toit_gc_collect_inplace` and, in the hosts' sweeping build, `toit_gc_collect_sweep` (plain Rust forwarders, outside `verus!` for `no_mangle`) | the C++ hands over a heap satisfying `entry::entry_ok`, which is `icollect::collect_ip`'s precondition; what the C++ must do before and after the call (`sandbox_gc_roots`, `sandbox_gc_verdicts`, verified/CONTRACTS.toml; `sandbox_gc_sweep_verdicts` after a sweep, section 12). The compacting collection and the sweep are proved to be spec collections (sections 10 and 12) |
| The minor entry (section 11) | `entry::derive_scavenge` (`external_body`, 24 `assume_new`), `toit_gc_collect_minor`: the minor collection's derivation point, linked only with CMake TOIT_SANDBOX_RUST_GC_GEN (hosts, default off) | the C++ hands over permissions satisfying `entry::entry_scav_ok` (S1-S5; S6 names placeholders of a heap model tied to no page word, section 11); the minor collection is proved memory-safe only [after gc/scavenger-fixes]; what the C++ does with the results is `sandbox_gc_minor_verdicts` (verified/CONTRACTS.toml): on its fallback (RUST_MINOR_FULL or 0) the heap is unchanged (proved, `entry::collect_minor_derived`), on RUST_MINOR_ABORT the VM stops |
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
`tn == 0 || 1 <= tn <= nf`, so its reservation of pages is 0; the sweeping entry keeps the table's pages, so its reservation of pages is 0 as well). In a VM built with TOIT_SANDBOX_RUST_GC_GEN the minor collection's glue takes up to min(2 nf, 64) spare pages before the call (`SandboxRustCollector::collect_minor`), admitted together against `TwoSpaceHeap::max_external_allocation` (the quota and the floor's room), held outside the page list during the call and added to it only when used; the minor collection does not use `space::PageSource` but `scavenge::OldPageSource` (`SlicePageSource` over the spares), whose contract states no quota clause (reviewed only). An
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

**The words** (`bridge::words_encode`, in the ensures of
`lemma_spec_collection_core_w` and `_ip_w` and in the conclusions of
`swbridge::lemma_ip_spec` and `swbridge::lemma_sw_spec`): for every object
`k` of the spec state after the collection and every word `w` of the
core's word view (`view::is_word`), the survivor `j = back[k]` is a live
object of `hf`; `j` is copied exactly when it lies in the collector's
pages (`copied(st, j) <==> from(hf, j)`, a clause of the predicate; by
section 3's premises every survivor but the program's read-only objects);
`hf`'s word `w` of `j` under `st.addr2` is the core's word
(`view::word_val`) of the spec object at the addresses `a2`; and if `j` is
copied, the page word at `j`'s place is initialized, is `shrink::cimg`'s
word, and is that same encoding. `ip_collected` (in
`lemma_spec_collection_core_w`, its premise `collected_objs`) puts that
place at the tagged address `a2[k]`. Not in the core's word view, so not
covered: the lengths, hash codes and bytes of strings and byte arrays, the
length, tag and address words of external ones (the core's
`blob_mem_ok`), the words of a stack object other than its header, and any
other word inside an object's size; for those of a copied survivor the
statement gives the page words as `hf`'s (references under `st.addr2`, a
shrunk stack as `cimg`), and of the read-only objects' words nothing is
stated. The core never sees this predicate (what stays assumed:
CONTRACTS.toml `gc_equiv_trans`).

**Strings and byte arrays** (`bridge::blobs_kept`, `bridge::blobs_same`,
in the same ensures and conclusions): every string and byte array of the
spec state after the collection is the saved state's object it
renumbers; its survivor `j = back[k]` is a string or byte array of the
collector's model, copied exactly when it lies in the collector's pages.
For every copied one (in a sweep every survivor in the pages, at its own
place) `obj(hf, j) == obj(h, j)`, header included, every word is raw,
and the page word at its place is its word from before: a byte array's
length word, a string's hash and length half words, the inline bytes up
to the end of the last word (a string's terminating byte and the padding
included), an external byte array's address and tag words, and an
external string's length and address words. `lemma_blob_frame` gives the
first: the weak-map and finalizer passes change only weak maps, zapped
arrays and the keys of callback nodes, which `weak::keys_ok` (E4) makes
instances; an external string or byte array may be the key of a
VM-finalizer node (`ObjectHeap::add_vm_finalizer`, when its memory is to
be freed; it sets the finalizer bit), and no pass changes the object a VM
node's key refers to. The core's `blob_mem_ok` after the call is not
proved (CONTRACTS.toml `gc_equiv_trans`); an external one's bytes are
off-heap, outside every permission the collector holds.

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
approved wording (the current text, with the sweep's and the minor
collection's wording, is `sandbox_gc_roots` in verified/CONTRACTS.toml):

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
How it is checked empirically: `TOIT_SANDBOX_GC_VERIFY=1` (hosts only,
src/sandbox_gc.cc, `verify_pages`) makes every collection check, after it,
that the kept pages are tiled by objects up to their tops and that every
root of `ObjectHeap::iterate_roots` and every reference slot of a kept
object is the start of an object on a kept page. Since 2026-12-26 freed
pages are no longer poisoned. Runs:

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
built with TOIT_SANDBOX_RUST_GC_SWEEP (hosts), of `toit_gc_collect_sweep`,
from `SandboxRustCollector::collect` (src/sandbox_gc.cc), as the policy
decides (`TwoSpaceHeap::rust_sweep_decide`; section 12); in a VM built
with TOIT_SANDBOX_RUST_GC_GEN (hosts) a collection may instead be a minor
one (section 11). Devices reach only `toit_gc_collect_inplace`. Trusted
processes keep the generational collector, except with the hosts' `-all`
modes and the devices' Kconfig `TOIT_SANDBOX_RUST_GC_ALL`, with which this
collector collects every format-2 heap; for a trusted heap E1 to E5 are
the hypothesis H-ROOTS-T (docs/sandbox-guarantee.md section 2.8),
UNPROVED. Without the option the crate is not built
(the VM's Rust library takes it as the optional dependency of its feature
`sandbox-gc`, verified/vmverify/staticlib).

**The derivation point.** `entry::derive` is the crate's first trusted
function (`external_body`; its body is 18 `assume_new`, verified/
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
  pages kept by a sweep also hold FreeListRegion headers (gaps of three
  words or more) and one-word fillers (gaps of one or two words) between
  and before objects below their tops, and in a VM built with
  TOIT_SANDBOX_RUST_GC_GEN the old pages also hold the objects minor
  collections promoted into such gaps and into their tails; the collector
  reads no word outside an object: `from_ok` constrains object words only,
  and trace, places, update and slide go by mark bits; after a sweep,
  `sweepst::sw_fl_done` proves the swept heap well formed (`heap_ok`) and
  its pages tiled up to their new tops (`freelist::rswept`), but E1 of the
  next collection is assumed again (no derivation point takes it from the
  previous result); that the heap is well formed after a minor collection
  is not proved, since it is not proved to be a spec collection
  [after gc/scavenger-fixes]; after its fallback (RUST_MINOR_FULL or 0) the
  heap is the one handed over (proved, `entry::collect_minor_derived`)); `ctab` is `program->class_bits`, `sw` is
  `Stack::v2_array_word()`, `null` the program's null object, `smin` the
  C++ shrink room (the sweeping entry passes `usize::MAX`
  itself: no stack shrinks), `map_cid`, `list_cid`, `tomb_cid`, `large_cid` the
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
  the glue gives it its first page), the `tused` table (`nf` words);
- **E6, the free-run output buffer** (the sweeping entry only:
  `entry::collect_inplace` passes `runs_cap = 0`, for which E6 says
  nothing). If `runs_cap > 0`: `runs_out` is the address of `3 * runs_cap`
  words and `run_cnt_out` the address of one word, both word-aligned, each
  ending below the top of the address space, which the collection may
  write (it never reads them, so their contents do not matter); the C++
  owns them for the duration of the call, and they are distinct from each
  other and from every other word E1-E5 describe (the heap's pages, the
  mark and line words, the root and node arrays, the class table, the page,
  mark, line and new-top tables); E3's exclusivity covers them. That the proof holds
  separate permissions for these words is how it states this. `runs_cap <=
  MAX_FREE_RUNS` (256) is part of E6 as well, but the verified caller
  establishes it: `entry::collect_sweep` clamps the C++'s `runs_cap` to
  `MAX_FREE_RUNS` before it calls `derive`.

  The glue (src/sandbox_gc.cc): `runs_out` is `runs_buf = take(3 * 256)`
  (l.1108), a slice of the heap's table block `TwoSpaceHeap::
  rust_gc_tables_` (one `malloc`, `rust_gc_reserve`, l.507-521), which
  `rust_gc_words` sizes with `3 * 256 + pages` words more under
  TOIT_SANDBOX_RUST_GC_SWEEP (l.502-504: the run buffer and `kmap`);
  `take` hands out consecutive slices of that block (l.1097), so the
  buffer is distinct from the other tables, and, being `malloc`ed, from
  the heap's chunks, their metadata, the class table and the C++'s root
  and node structures. `runs_cap` is the constant 256 (l.1156).
  `run_cnt_out` is `&run_cnt`, a local `uword` of
  `SandboxRustCollector::collect` (l.1147), on the C++ stack and so
  distinct from all of the above. After the call, in a VM built with
  TOIT_SANDBOX_RUST_GC_GEN, `TwoSpaceHeap::rust_gen_after_full` reads
  `run_cnt` and the first `3 * run_cnt` words (`runs_out_`, `run_cnt_`,
  l.1229-1230; l.784-798); without that option they are not read. What the C++ does with
  them is part of the assumption `sandbox_gc_sweep_verdicts`.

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
instead (section 12).

**Checked at run time** (hosts, `TOIT_SANDBOX_GC_VERIFY=1`, `verify_pages`):
after every collection the kept pages must be tiled by objects up to
their new tops, and every root (`ObjectHeap::iterate_roots`) and every
reference slot of every object of the kept pages must be the start of an
object on a kept page, below its new top. Since 2026-12-26 the rest of a
page is no longer overwritten with a poison word.

**Model-checked** (ESBMC 8.6, bounded, LP64 and ILP32, the VM's code
extracted from src/; a mutant per property group): the verdicts
(`rust_gc_node_count_of`, `rust_gc_fill_nodes_of`,
`rust_gc_apply_verdicts_of`; jobs `gc-nodes*`, `verified/cxx/harness/
gc_nodes.cc`, branch proofs/verdict-apply-main): lists of up to 2
registered, 2 queued and 2 VM nodes (count and array), 1/1/1 and 2/1/1
(acting on the verdicts). **Not model-checked since 2026-12-26: the page
half** (`TwoSpaceHeap::collect` with `SandboxRustCollector::collect`,
which devices run). Its jobs (`gc-rebuild-empty`, `gc-rebuild`,
`gc-rebuild-two`, each also in the ESP32 configuration and in the
devices' struct layout, with the harness `verified/cxx/harness/gc_rebuild.cc`)
were removed, and `SandboxRustCollector::collect` was rewritten in the
same commit, so their earlier verdicts (E1, E3 and E5 as above, E2's
order, what this section says the C++ does after the call, the
accounting the heap-quota jobs assume) do not carry over. Reviewed: all
of it. UNPROVED, with its plan: docs/sandbox-guarantee.md section 2.8,
item U4 (port the removed harness to the rewritten function).

**Memory**: the glue's tables belong to the heap
(`TwoSpaceHeap::rust_gc_tables_`, src/sandbox_gc.cc `rust_gc_words`): a
full collection takes `5 nf + 2 nroots + 6 max(nn, 1) + 2 nvm` words
(`nvm` the VM nodes among the `nn` finalizer nodes; a 64 kB heap of 4 kB
pages: 80 words, plus two per root, the globals included, six per
finalizer node (counted as one when there is none) and two more per VM
node), and in a VM built with
TOIT_SANDBOX_RUST_GC_SWEEP (hosts) `nf + 768` words more (the kept-page
map and the FreeRun buffer; for that heap 864 words in all, plus the
roots' and nodes'). In a VM built with
TOIT_SANDBOX_RUST_GC_GEN (hosts) a minor collection takes, from the same
buffer, `2 nf + 3 ocap + 3 nspares + 2 nroots + 6 max(nn, 1) + 2 nvm + 64`
words (`nf` the young pages, at most 32; `nspares = min(2 nf, 64)`;
`ocap = no + nspares`, `no` the old pages), and the heap keeps besides
the buffer the old-page records (two words per old page of their
capacity, at least 16 pages) and 768 words for the FreeRuns (allocated
once). The buffer is kept from one collection to the next and grown,
when a page is added, to the next full collection's size plus 256 words
(`RUST_GC_TABLE_SLACK`: room for 128 more roots or 32 more VM finalizer
nodes; 64 words, 16 roots and 4 nodes, before 2026-12-26), so a
collection normally allocates nothing. A collection whose tables must
grow and can't is skipped before anything is written: the heap is unchanged
and the allocation that asked for it fails with OUT_OF_MEMORY
(tests/sandbox/rust-gc/table-oom-test.toit); a page whose tables can't grow
is not added; a minor collection whose tables or records can't grow is
not run (a full collection runs instead). Nothing in the glue stops the
VM for want of memory.

## 11. The minor collection's entry (`entry.rs`, TOIT_SANDBOX_RUST_GC_GEN)

It applies to a VM built with CMake TOIT_SANDBOX_RUST_GC_GEN (hosts only,
default off; selected per run with `TOIT_SANDBOX_GC=rust-inplace-minor[-all]`
or `rust-minor-sweep[-all]`). Devices do not link it. The minor collection
of 2026-12-19 (`entry::derive_minor`, `gmin::minor_collect`, aging, the
split rule and the combined modes with an evacuation) was removed on
2026-12-26; its texts (T1, GENERATIONAL.md section 9) are not in force.

| Kind | Items | Statement |
|---|---|---|
| The minor entry | `entry::derive_scavenge` (`external_body`, 24 `assume_new`): the crate's second derivation point; `toit_gc_collect_minor` (a plain Rust forwarder, outside `verus!` for `no_mangle`) | `entry::entry_scav_ok`, clauses S1-S5: permissions, table lengths and address bounds; S6: placeholders of a heap model, tied to no page word (below) |
| After a minor | `sandbox_gc_minor_verdicts` (verified/CONTRACTS.toml) | what the C++ does with the results and on the fallback, and the policy obligation `rust_gen_full_next_`; on its fallback (RUST_MINOR_FULL or 0) the heap is unchanged (proved, `entry::collect_minor_derived`), on RUST_MINOR_ABORT the VM stops |

**What is proved.** `entry::collect_minor` (verified) checks the young
pages (`space::check_ftab`; on a failure it returns 0 having written
nothing) and the capacities (`ocap <= MAX_OLD_PAGES`, `nspares <=
MAX_SPARES`, `no + nspares <= ocap`, `runs_cap <= MAX_FREE_RUNS`; otherwise
`MINOR_RESULT_FULL` before anything is written), loads the tables and the FreeRuns that pass `entry::load_runs`'s checks:
page `< no`, at least `MIN_REUSE_WORDS` (8) words, below the page's top, a
FreeListRegion of exactly the run's length (words `[free_region_word,
len * W, 0]`), disjoint from the runs loaded before. All of these are
proved: `load_runs`' ensures state the bounds (`runs_ok`), the three words
as read (`runs_regions`) and pairwise disjointness. It then calls
`scav_run::scavenge_minor`. That function first checks the capacity
(`minor_capacity_ok`: `nspares * pw > 2 * nf * (pw - 1)` and room in the
page table) and returns `Refused` having changed nothing (proved) when it
fails; after the check, the allocator cannot run out of room (proved). It
then dirties the running stack's card, hides the young weak maps,
scavenges, and returns either `Done` (proved: every old card byte 0; a
successful drain has scanned the whole spare chain, `chain_done`) or
`Abort` where it notices a malformed heap, possibly after writes. The
`Abort` cases are: a decode failure or a bad free region; the copy budget
or the drain's fuel used up with work left; a forwarded finalizer key
whose copy is off the old pages; a finalizer key on neither the young nor
the old pages or not a heap reference; an active VM-finalizer key that is
not a byte array or string. A forwarded object other than a key is not
checked. Verus proves that every read and write stays inside the
permissions `derive_scavenge` hands over, that every loop terminates and
that no arithmetic overflows; the nopanic check finds no panic path.
`scavenge_minor`'s other ensures are shapes (`fp_init`, `op_init`,
`old_cards_shape`, the lengths, `old_used <= pw - 1`, `runs_ok`,
`src_inv`). `collect_minor` ensures `r == 0 || r == MINOR_RESULT_FULL ||
r == MINOR_RESULT_ABORT || (1 <= r && r - 1 <= ocap)`. Over
`derive_scavenge`'s permissions, `entry::collect_minor_derived`, whose
result `collect_minor` returns whenever it calls it, ensures two more
things. On 0 and `MINOR_RESULT_FULL` every young- and old-page word, card
byte, root, node word, old-table entry, run-table word, the run count and
the tail cursor are as handed over (`minor_unchanged`; the spare pages are
not in it: on `Refused` `scavenge_minor` leaves its spare source
unchanged). On `Done` with `n = r - 1` old pages, the first `n` entries of
the three old tables are written (`n` at least the `no` handed over),
every used-word entry is at most `pw - 1`, the permissions cover every word
and card byte of the pages those entries name (`op_init`,
`old_cards_shape`), every old card byte is 0 and the run count is at most
the run capacity (`minor_done`); nothing relates the new tables to the old
ones. It is **not**
proved that every live young object survives with its contents, that every
reference to it is updated, or that the weak-map and finalizer verdicts
follow `fin::fate_gen` (proved, with `theorem_old_key_keep`, but used by no
executable code). The minor collection is therefore not proved to be a
spec collection (CONTRACTS.toml `gc_equiv_trans` (3); plan:
docs/sandbox-guarantee.md section 2.8, U2) [after gc/scavenger-fixes].

**The derivation point, clause by clause** (`entry::entry_scav_ok`; the 24
`assume_new` in groups, verified/TRUSTED.toml):

- **S1, the young pages and the class table** (`nullid`, `fss`, `cbs` of
  the context; `ro`, `fp`): `ctx_ok`, `ftab_ok`, `ctab_ok`, `pw >= 4`,
  `pw` a multiple of `CARD_WORDS`, `fp_init` (every young page word
  readable). Backed: the glue's young table (`SemiSpace::chunk_list_`
  after the old prefix, insertion-sorted), checked by `check_ftab`;
  `ctab` and the class ids as for section 10.
- **S2, the roots and the finalizer nodes** (`rp`, `np`): the root words
  and `6 * nn` node words exist and are initialized, `ncb <= nn`. Not
  assumed: that the roots are complete or that the node kinds and keys are
  right (`derive`'s E2 and E4); `sandbox_gc_roots` states them for the
  C++, but no proof about the minor collection uses them.
- **S3, the old pages** (`op`, `cp`, `ob_g`, `ou_g`, `oc_g`, `otab_p`,
  `oused_p`, `cdtab_p`): old pages `0..no` with every word readable and
  writable, their card bytes (`old_cards_shape`, provenance of `cbase`),
  the tables `otab`, `oused`, `cdtab` of length `ocap` holding the
  starts, used words (`<= pw - 1`) and card addresses of pages `0..no`.
  Backed: the glue's records `rust_gen_old_`, `rust_gen_used_`
  (`collect_minor` stops the VM if the page list lost the old prefix) and
  `GcMetadata::remembered_set_for`; reviewed. The jobs that checked these
  tables (`gen-glue-old-tables`, `gen-glue-relink`, `gen-glue-full`) were
  removed on 2026-12-26.
- **S4, the FreeRun and tail I/O words** (`runs_p`, `nruns_p`, `tail_p`):
  the permissions of `3 * runs_cap` run words, the run count and the tail
  cursor. Backed: `TwoSpaceHeap::rust_gen_runs_` (`3 * RUST_GEN_MAX_RUNS`
  words, calloc), reviewed.
- **S5, the spare pages** (`sp_b_g`, `sp_c_g`, `sp_b_p`, `sp_c_p`,
  `sp_ops`, `sp_cps`): `nspares` spare pages, each with all its words and
  card bytes. Backed: `ObjectMemory::allocate_chunk` called `nspares` times
  before the call, after one admission of all of them against
  `TwoSpaceHeap::max_external_allocation`; reviewed.
- **S6, placeholders of the functional proof's assumptions**
  (`entry::scav_heap_model`): there exist an `OCtx` over the handed-over
  old tables, a heap model `h` and old-object locations `ol` with
  `scav_heap_wf` (`gen::mheap_ok`, the old pages `freelist::rtiled`),
  `scav_cards_complete` (`gen::rs_ok` with one old object excepted),
  `scav_runs_dead` (`freelist::runs_free`, `runs_regions` over the
  handed-over runs) and `scav_roots_complete` (`statement::roots_in`,
  `fin::node_in`). No clause ties `h` to the old pages' words or addresses
  (no `gscan::old_ok`, `gscan::owords_ok`) or to the young pages, and no
  proof uses them. They constrain the real heap only in this: the
  handed-over runs are pairwise disjoint 3-word FreeListRegions of at
  least `MIN_REUSE_WORDS` words below their page's top, the root and node
  words that point into young pages point at distinct positions below the
  sentinel, and the class table has a class that can serve as the null
  object. `entry::lemma_scav_placeholder_constrains_no_words_or_cards`
  (verified) proves that they hold for any old-page words and any card
  bytes. Backed, for the runs: the sweep (`sweepst::lemma_sw_fl_old`),
  the remap in `TwoSpaceHeap::rust_gen_after_full` (it keeps a run only
  after the previous kept run and with its three words intact) and no
  write into a run before the minor collection (reviewed; `collect_minor`
  stops the VM if the current allocation top lies on an old page below
  that page's recorded top; a window that started below the top and has
  since passed it is not detected); for the roots and nodes, the glue's
  root and node lists (reviewed). The first step of U2 stage S1 ties them
  (docs/sandbox-guarantee.md section 2.8).

**What `derive_scavenge` implies without stating it.** Every region above
is a separate tracked permission, so Verus also gets that they are
pairwise disjoint: young pages, old pages, spares, card bytes, roots,
nodes and tables. That is an assumption about the C++ (distinct chunks,
distinct slices of the table buffer, the card table's bias); reviewed, not
written in `entry_scav_ok`.

**What `derive_scavenge` does not assume about the real heap, and what is
therefore UNPROVED** (each is needed for the minor collection to be
correct; S6 names each as a placeholder over a model tied to no page word;
plan: docs/sandbox-guarantee.md section 2.8, U2 stage S1):

- no `heap_ok`: nothing says the young and old pages hold well-formed
  objects; the scavenger decodes defensively and aborts where it notices a
  malformed heap (`ScavOutcome::Abort`, the glue stops the VM; D2);
- no tiling (`rtiled`) of the old pages' real words;
- no remembered-set invariant (H-CARDS-U, H-CARDS-T: every old object with
  a reference to a young object has its header's card dirty); tested only,
  by `verify_minor_cards` before every minor collection in the verify mode
  (D5); a violation the scavenger cannot see leaves a dangling old slot (no
  abort);
- nothing says the FreeRuns describe dead space (D4): `entry::load_runs`
  checks their bounds, their three words and their disjointness, not their
  interior;
- nothing about root completeness.

**Verify mode** (hosts, `TOIT_SANDBOX_GC_VERIFY=1`; a test aid, not a
check of the trusted base in production): before a minor collection the
remembered-set invariant (every old object but the running stack with a
young reference in a reference slot has a dirty header card;
`verify_minor_cards`); after it, `verify_pages` over the old pages (tiling
up to the used words; every root and every reference slot of an old
object an object start on an old page). It does not check that every
object reachable before the collection survived, nor its contents. Since
gc/scavenger-fixes the checks after a minor collection skip the old pages
whose words, object starts and top are exactly unchanged since the last
check (a copy compared with `memcmp`, no hash; src/sandbox_gc.cc,
`RustVerifyCache`); every page is walked again when a page left or moved,
or a changed page lost an object start, and the checks after a full
collection walk every page.

## 12. The sweeping entry (TOIT_SANDBOX_RUST_GC_SWEEP)

With CMake TOIT_SANDBOX_RUST_GC_SWEEP (hosts only, default off) a full
collection of a heap the proved collector collects is, as
`TwoSpaceHeap::rust_sweep_decide` decides, a compaction
(`toit_gc_collect_inplace`, section 10) or a FreeListRegion sweep
(`toit_gc_collect_sweep`). Devices do not link it. The sweep of 2026-12-19
(`sweepst::collect_sw`), the evacuation (`toit_gc_collect_evacuate`,
CMake option `TOIT_SANDBOX_RUST_GC_EVACUATE`) and the tails and bound-rule
knobs were removed on 2026-12-26; their texts (SWEEP.md 6.1, EVACUATE.md
9.8) are not in force.

| Kind | Items | Statement |
|---|---|---|
| The entry | `entry::collect_sweep` (verified; it calls `entry::derive` with `smin = usize::MAX` and `runs_cap` clamped to 256), the forwarder `toit_gc_collect_sweep` (a plain Rust item, verified/TRUSTED.toml) | no new derivation point: `entry::derive`'s E1-E6 (section 10) |
| After a sweep | `sandbox_gc_sweep_verdicts` (verified/CONTRACTS.toml) | what the C++ does with a sweep's results: the roots and verdicts as for `sandbox_gc_verdicts`, the pages with a non-zero new top kept, at most one page of top 0 kept, the others freed, mark bits cleared, the window and the waste updated, the FreeRuns recorded for the minor collection |

**What is proved.** `freelist::collect_sw_fl` is proved memory-safe and
functionally: its ensures is `sweepst::sw_fl_done` (every survivor at
its address with the words of the heap the trace's weak-map and
finalizer passes leave; the roots and finalizer nodes with
`fin::fate`'s verdicts; the new tops with their zero sentinels; every
page tiled up to its new top by the survivors, one-word fillers and
FreeListRegions, `freelist::rswept`; the recorded FreeRuns dead gaps of
at least 8 words below their page's new top, in (page, offset) order,
`freelist::runs_swept`). `entry::collect_sweep`'s proof block obtains
it and proves that the C++'s `runs_out[0..3 * *run_cnt_out)` holds the
first `*run_cnt_out` of those runs (`entry::run_out`);
`swbridge::lemma_sw_spec` turns `sw_fl_done` into the spec's
collection, through the compaction's bridge
(`bridge::lemma_spec_collection_core_ip_w`; CONTRACTS.toml
`gc_equiv_trans` (2)). As for the compaction, this composition is read,
not one checked theorem: the entry's C ABI ensures bounds only its
result, and the bridge's spec-side premises come from the core.
`sweepst::lemma_sw_fl_old` restates the runs for a following minor
collection (`freelist::runs_free`, `runs_regions`, `rtiled`), for the
page numbering of the call; the minor collection's entry does not
require it yet.

**The glue** (`sandbox_gc_sweep_verdicts`, the policy
`rust_sweep_decide`, `rust_gen_after_full`) is reviewed and tested
(sweep-test, sweep-refusal-test, minor-test in `rust-minor-sweep-all`,
verify mode). It is not model-checked since 2026-12-26: the
`gc-rebuild-sweep*`, `gc-sweep-tails` and `heap-quota-swept*` jobs were
removed (docs/sandbox-guarantee.md section 2.8, U4, U6, U7).
