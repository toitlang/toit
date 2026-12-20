# Copyright (C) 2026 Toit contributors.
#
# The model-checker job of the sweep policy with the old pages' free tails
# counted as waste (TOIT_SANDBOX_GC_WASTE_TAILS=1, off by default; a policy
# knob of the combined modes; verified/gc/SMALLHEAPS.md sections 5.1 and
# 5.10), its family and mutants in this one file (sourced by run.sh with the
# other areas: every helper of run.sh is defined). The harness is
# ../harness/sweep_tails.cc; the function under test,
# TwoSpaceHeap::rust_sweep_decide, and its reasons are extracted from
# src/sandbox_gc.cc (sweep_tails_inc) and compiled with the sweep, the
# evacuation and the minor collection's options, so that the knob's block
# (under TOIT_SANDBOX_RUST_GC_GEN) is in it: the gc-rebuild jobs compile the
# function without it. Hosts only: LP64 and ILP32 (the options are not
# offered for devices).

SWEEP_TAILS_CONFIG=(-DTOIT_SANDBOX_COPYING_HEAP -DTOIT_SANDBOX_RUST_GC -DTOIT_SANDBOX_RUST_GC_SWEEP
                    -DTOIT_SANDBOX_RUST_GC_EVACUATE -DTOIT_SANDBOX_RUST_GC_GEN)

# sweep_tails_inc SRC DIR: the reasons and the policy, each found once, into
# DIR/sweep_tails.inc.
sweep_tails_inc() {
  local src="$1" inc="$2"
  mkdir -p "$inc" &&
  awk '/^enum RustSweepReason \{$/ { en=1; found++ }
       en { print; if (/^};$/) en=0; next }
       /^bool TwoSpaceHeap::rust_sweep_decide\(/ { active=1; found++ }
       active { print }
       active && /^}$/ { active=0 }
       END { if (found != 2 || active || en) exit 1 }' "$src/sandbox_gc.cc" > "$inc/sweep_tails.inc"
}
# sweep_tails JOB ABI BITS [OPTIONS...]: the family JOB (properties hold).
sweep_tails() {
  local job="$1" abi="$2" bits="$3" name="$1/$2"
  shift 3
  filtered_out "${name%%/*}" "${name#*/}" && return 0
  local inc="$ACXX_WORK/$job-$(abi_tag "$abi" "$bits")"
  rm -rf "$inc"
  sweep_tails_inc "${CXXV_SRC:-$REPO_ROOT/src}" "$inc" || { echo "FAIL  $name: the functions under test are not found once each"; return 1; }
  cpp_equivalence "$job" "$abi" "$bits" sweep_tails "-I$inc" "${SWEEP_TAILS_CONFIG[@]}" "$@"
}
# sweep_tails_mutant JOB ABI BITS PROPERTY FROM TO [OPTIONS...]: a defect of
# src/sandbox_gc.cc that must violate PROPERTY.
sweep_tails_mutant() {
  local job="$1" abi="$2" bits="$3" property="$4" from="$5" to="$6"
  shift 6
  mc_select "$job/$abi" || return 0
  local inc="$ACXX_WORK/$job-$(abi_tag "$abi" "$bits")"
  rm -rf "$inc"
  MUTANT_PREPARE="sweep_tails_inc {SRC} $inc" cpp_violation "$job" "$abi" "$bits" sweep_tails sandbox_gc.cc \
    "$property" "$from" "$to" "-I$inc" "${SWEEP_TAILS_CONFIG[@]}" "$@"
}

for abi in LP64:64 ILP32:32; do
  a="${abi%:*}" b="${abi#*:}"
  spawn sweep_tails gc-sweep-tails "$a" "$b"
  # The knob lets a small heap's collection skip the small-heap rule: the
  # tails then enter before the waste rule.
  spawn sweep_tails_mutant gc-sweep-tails-small "$a" "$b" \
    "tails_late: outside the waste rule the knob changes nothing" \
    "  } else if (size() < rust_sweep_min_bytes()) {" \
    "  } else if (size() < rust_sweep_min_bytes() && !rust_sweep_waste_tails()) {"
  # The tails replace the waste instead of adding to it: a compaction can
  # turn into a sweep.
  spawn sweep_tails_mutant gc-sweep-tails-less "$a" "$b" \
    "tails_only_more: the knob only turns a sweep into a compaction or an evacuation, or a compaction into an evacuation" \
    "      waste += rust_gen_old_count_ * TOIT_PAGE_SIZE - rust_gen_old_bytes_;" \
    "      waste = rust_gen_old_count_ * TOIT_PAGE_SIZE - rust_gen_old_bytes_;"
  # The system process's heap relaxed by the bound rule although its tails
  # do not count (review of the bound rule, A6).
  spawn sweep_tails_mutant gc-sweep-tails-system-rule "$a" "$b" \
    "tails_system_rule: without its tails counted the system process's heap compacts at the growth mark and at a refused page" \
    "    if (rust_gc_kind(owner) == PrimitivePolicy::SYSTEM && !tails_counted) rule = 0;" \
    "    if (false) rule = 0;"
  # The exception lifted by the knob alone, as before 2026-12-20 (finding 1
  # of the independent check of the bound rule's texts): the system
  # process's heap relaxed while the waste rule does not count its tails
  # (generations inactive, or the tails not counted for it).
  spawn sweep_tails_mutant gc-sweep-tails-system-knob "$a" "$b" \
    "tails_system_rule: without its tails counted the system process's heap compacts at the growth mark and at a refused page" \
    "    if (rust_gc_kind(owner) == PrimitivePolicy::SYSTEM && !tails_counted) rule = 0;" \
    "    if (rust_gc_kind(owner) == PrimitivePolicy::SYSTEM && !(rust_sweep_waste_tails() && rust_sweep_tails_counted(owner))) rule = 0;"
done
