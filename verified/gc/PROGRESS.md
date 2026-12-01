# verified/gc progress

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
