# Copyright (C) 2026 Toit contributors.
#
# The finalizer nodes around a whole-heap collection by the proved collector
# (CMake TOIT_SANDBOX_RUST_GC; H-GC-R of docs/sandbox-guarantee.md, the
# assumption sandbox_gc_verdicts): rust_gc_node_count_of,
# rust_gc_fill_nodes_of and rust_gc_apply_verdicts_of (src/heap.cc; the
# ObjectHeap members pass the heap's lists), the harness ../harness/
# gc_nodes.cc with CXXV_NODES_MINOR=0; jobs and mutants in this one file
# (sourced by run.sh with the other areas: every helper is defined). The
# minor collection's family of the same harness, gen-glue-apply, is in
# gen.sh. Families:
#   gc-nodes-array  the count and the array (CXXV_NODES_PART=0), lists of up
#                   to 2 registered, 2 queued and 2 VM nodes;
#   gc-nodes        acting on the verdicts (CXXV_NODES_PART=1), up to 1 of
#                   each (every pair of lists, the queue's order with a newly
#                   queued node behind a queued one);
#   gc-nodes-wide   the same with up to 2 registered nodes (slow tier).
# Each mutant is a minimal defect of src/ that must violate exactly the named
# property (the harness checks the groups in the order count, fill, left,
# verdict, free, delete, lists, keep, queue, order, so that each mutant's
# first violated property is its own). The unwinding bound is the largest
# list plus 2 (a list's loops run at most its length plus one times).

GC_NODES_CONFIG=(-DTOIT_SANDBOX_COPYING_HEAP -DTOIT_SANDBOX_RUST_GC -DCXXV_NODES_MINOR=0)
GC_NODES_ARRAY=("${GC_NODES_CONFIG[@]}" -DCXXV_NODES_PART=0 -DCXXV_NC=2 -DCXXV_NQ=2 -DCXXV_NV=2 --unwind 8)
GC_NODES_APPLY=("${GC_NODES_CONFIG[@]}" -DCXXV_NODES_PART=1 -DCXXV_NC=1 -DCXXV_NQ=1 -DCXXV_NV=1 --unwind 5)
GC_NODES_WIDE=("${GC_NODES_CONFIG[@]}" -DCXXV_NODES_PART=1 -DCXXV_NC=2 -DCXXV_NQ=1 -DCXXV_NV=1 --unwind 6)

# gc_nodes_mutant NAME ABI BITS OPTIONS-ARRAY PROPERTY FROM TO: a mutant of
# src/heap.cc run with the family's options (the array's name).
gc_nodes_mutant() {
  local name="$1" abi="$2" bits="$3" property="$5" from="$6" to="$7"
  local -n gc_nodes_options="$4"
  spawn cpp_violation "$name" "$abi" "$bits" gc_nodes heap.cc "$property" "$from" "$to" "${gc_nodes_options[@]}"
}

for abi in LP64:64 ILP32:32; do
  a="${abi%:*}" b="${abi#*:}"
  spawn cpp_equivalence gc-nodes-array "$a" "$b" gc_nodes "${GC_NODES_ARRAY[@]}"
  spawn cpp_equivalence gc-nodes "$a" "$b" gc_nodes "${GC_NODES_APPLY[@]}"
  spawn cpp_equivalence gc-nodes-wide "$a" "$b" gc_nodes "${GC_NODES_WIDE[@]}"
  # keep: a kept VM node's moved key not written back (each family, both
  # word sizes).
  for family in gc-nodes:GC_NODES_APPLY gc-nodes-wide:GC_NODES_WIDE; do
    gc_nodes_mutant "${family%%:*}-keep" "$a" "$b" "${family#*:}" \
      "keep: a node with KEEP stays in its list with the collector's key and lambda" \
      "    vm->set_key(key);" \
      "    USE(key);"
  done
  # fill: a queued node handed over with the registered kinds.
  gc_nodes_mutant gc-nodes-array-fill "$a" "$b" GC_NODES_ARRAY \
    "fill: each node's kind, key and lambda in list order" \
    "    put(callable->keep_after_callback() ? 3 : 2, callable->key(), callable->lambda());" \
    "    put(callable->keep_after_callback() ? 1 : 0, callable->key(), callable->lambda());"
done

# The other groups: one mutant each, LP64.
# count: the queue's nodes not counted.
gc_nodes_mutant gc-nodes-array-count LP64 64 GC_NODES_ARRAY \
  "count: the callback nodes, and every node in the array" \
  "  for (auto node : runnable_finalizers_) { USE(node); callbacks++; }
  word count = callbacks;
  for (auto node : registered_vm_finalizers_) { USE(node); count++; }" \
  "  word count = callbacks;
  for (auto node : registered_vm_finalizers_) { USE(node); count++; }"
# verdict: a callback node's verdict taken as DELETE whatever it is.
gc_nodes_mutant gc-nodes-verdict LP64 64 GC_NODES_APPLY \
  "verdict: a verdict the node's kind cannot get is fatal" \
  "  if (verdict != RUST_GC_DELETE) FATAL(\"sandbox Rust GC: verdict %zu for a callback node\", static_cast<size_t>(verdict));
  delete callable;" \
  "  delete callable;"
# free: a FREEd node's external memory not freed (leaked).
gc_nodes_mutant gc-nodes-free LP64 64 GC_NODES_APPLY \
  "free: a FREEd node's external memory freed once, with the words read before the collection; no other" \
  "    vm->free_external_memory(memory, size);" \
  "    USE(memory); USE(size);"
# delete: a dead VM node unlinked but not deleted.
gc_nodes_mutant gc-nodes-delete LP64 64 GC_NODES_APPLY \
  "delete: a node with DELETE or FREE is deleted exactly once, no other node" \
  "  delete vm;
  return true;" \
  "  return true;"
# lists: a registered node with QUEUE moved to the queue but left linked.
gc_nodes_mutant gc-nodes-lists LP64 64 GC_NODES_APPLY \
  "lists: no node is in two lists, or twice in one" \
  "    return true;  // Unlinked here, appended to the queue by the caller." \
  "    return false;"
# queue: a registered node with QUEUE unlinked but never queued.
gc_nodes_mutant gc-nodes-queue LP64 64 GC_NODES_APPLY \
  "queue: a node with QUEUE is in the queue with the collector's key and lambda" \
  "    queued.append(callable);
    return true;  // Unlinked here, appended to the queue by the caller." \
  "    return true;  // Unlinked here, appended to the queue by the caller."
# order: a queued node with QUEUE queued again (behind the newly queued).
gc_nodes_mutant gc-nodes-order LP64 64 GC_NODES_APPLY \
  "order: each list is exactly its kept nodes in order, the queue then the newly queued nodes in order" \
  "    if (verdict == RUST_GC_KEEP || in_queue) return false;" \
  "    if (verdict == RUST_GC_KEEP) return false;"
