# Copyright (C) 2026 Toit contributors.
#
# Allocation after a sweep or an evacuation, and the heap accounting in the
# combined modes (docs/sandbox-guarantee.md 2.8, "Allocation after a sweep
# or an evacuation", list items (b) and (c); verified/gc/GENSWEEP.md 7.2).
# Sourced by run.sh with the other areas (its helpers heap_quota,
# heap_quota_mutant and RUST_GC_CONFIG are defined).
#
# heap-quota-swept-grow, heap-quota-swept-comb-grow (harness
# ../harness/heap_quota_swept.cc): "nothing is allocated below a kept top",
# by induction from the state a sweep or an evacuation leaves (SWEEP.md
# 6.1's (S4); with generations, GENSWEEP.md 7.1 clause 5): the allocation
# path of the copying mode (copying_allocate, copying_allocate_slow) never
# returns memory below the kept top of its page and keeps the window and the
# reopenable tail at or above their pages' kept tops. The sweep's build
# (CMake TOIT_SANDBOX_RUST_GC_SWEEP) and the combined one (with
# TOIT_SANDBOX_RUST_GC_EVACUATE and TOIT_SANDBOX_RUST_GC_GEN: the
# generational branches of copying_allocate_slow); hosts' widths and the
# devices' page size (ILP32-4k: the function has no device branch, the
# options are hosts' only). Mutant: the tail reopened at its page's start
# instead of the top the glue named (in every configuration class).
#
# heap-quota-rust-comb-grow, heap-quota-rust-comb-step (harness
# ../harness/heap_quota_rust.cc, unchanged): the heap accounting invariant
# (A) to (E) in the combined build, all three options: GROW with the
# generational branches, and REFUND and LIMIT with the collection by the
# evacuation variant of H-GC-R (a full collection keeps a non-empty subset
# of the pages and at most the target pages it admitted against the quota:
# gc-rebuild-evac*'s "quota" and gc-rebuild-gen-evac*; a minor collection
# keeps a subset of the pages and adds none: the `kept <= new_bytes`
# disjunct). Mutants: the reopening at a refused page removed (as
# heap-quota-rust-gen-no-reopen); the trusted heap's limit not capped (as
# heap-quota-rust-evac-trusted-limit).

SWEPT_CONFIG=("${RUST_GC_CONFIG[@]}" -DTOIT_SANDBOX_RUST_GC_SWEEP)
SWEPT_COMB_CONFIG=("${SWEPT_CONFIG[@]}" -DTOIT_SANDBOX_RUST_GC_EVACUATE -DTOIT_SANDBOX_RUST_GC_GEN)
for abi in LP64:64 ILP32:32 ILP32-4k:32; do
  a="${abi%:*}" b="${abi#*:}"
  pages=()
  if [ "$a" = ILP32-4k ]; then pages=(-DTOIT_HOST_SMALL_PAGES); fi
  for family in swept swept-comb; do
    if [ "$family" = swept ]; then cfg=("${SWEPT_CONFIG[@]}" "${pages[@]}"); else cfg=("${SWEPT_COMB_CONFIG[@]}" "${pages[@]}"); fi
    spawn heap_quota equivalence "heap-quota-$family-grow" "$a" "$b" heap_quota_swept "${cfg[@]}" --unwind 3
    spawn heap_quota_mutant "heap-quota-$family-tail-start" "$a" "$b" heap_quota_swept sandbox_gc.cc \
      "kept: an allocation never returns memory below the kept top of its page" \
      "    semi_space_.top_ = rust_tail_top_;" "    semi_space_.top_ = rust_tail_chunk_->start();" \
      "${cfg[@]}" --unwind 3
  done
  cfg=("${SWEPT_COMB_CONFIG[@]}" "${pages[@]}")
  spawn heap_quota equivalence heap-quota-rust-comb-grow "$a" "$b" heap_quota_rust "${cfg[@]}" -DCXXV_HEAP_OPS=1 --unwind 3
  spawn heap_quota equivalence heap-quota-rust-comb-step "$a" "$b" heap_quota_rust "${cfg[@]}" -DCXXV_HEAP_OPS=12 --unwind 3
  spawn heap_quota_mutant heap-quota-rust-comb-no-reopen "$a" "$b" heap_quota_rust sandbox_gc.cc \
    "a refused fresh page reopens the last old page's tail when the object fits it" \
    $'    if (old_tail_fits) {\n      copying_closed_used_ -=' \
    $'    if (false) {\n      copying_closed_used_ -=' \
    "${cfg[@]}" -DCXXV_HEAP_OPS=1 --unwind 3
  spawn heap_quota_mutant heap-quota-rust-comb-trusted-limit "$a" "$b" heap_quota_rust sandbox_gc.cc \
    "the limits stay within the quota" \
    "if (max > 0 && wanted > max) wanted = max;" "" \
    "${cfg[@]}" -DCXXV_HEAP_OPS=12 --unwind 3
done
