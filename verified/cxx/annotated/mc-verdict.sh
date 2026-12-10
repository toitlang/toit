# Copyright (C) 2026 Toit contributors.
#
# How a job that expects a violation decides it (sourced by run.sh, and by
# mc-verdict-self-test.sh with a stand-in for run.sh's mc_run): a mutant
# (cpp_violation, device_mutant) or a finding (cpp_finding) is `ok` when
# ESBMC shows a violation of exactly the expected property. README,
# "Mutation coverage", how a mutant's verdict is decided.
#
# ESBMC (without --multi-property) solves one formula for all claims and
# prints the trace of one model: the first claim, in program order, that
# this model violates. Which model the solver returns is fixed for a fixed
# input but changes with any change of the formula (a header that adds a
# global, 2026-12-10): when the mutation makes several harness assertions
# fail, the property printed first can change without any change of what
# the mutant does. A first violation of another harness assertion is
# therefore rechecked (mc-recheck.sh): the same command line once more
# without the claims of the harness assertions shown violated so far;
# ESBMC's own checks (overflow, bounds, pointers, unwinding) and every other
# assertion stay, and ESBMC assumes none of the dropped ones. The mutant is
# killed only when such a run prints a trace whose first violation is the
# expected property: a counterexample, on that run, to exactly that
# property, on which no kept check fails before it.

# mc_violation_line LOG N: line N (1: the location, 2: the message) of the
# first "Violated property:" block of LOG, without its indentation.
mc_violation_line() {
  sed -n '/^Violated property:$/{n;'"$([ "$2" = 2 ] && echo 'n;')"'s/^  //p;q}' "$1"
}

# mc_expected_violation NAME LOG PROPERTY COMMAND...: for a job (COMMAND,
# its log LOG) that mc_run judged "property violated": returns 0 when
# ESBMC showed PROPERTY violated (MC_RECHECK_NOTE then says by which
# recheck, else empty); otherwise 1, with MC_VERDICT and MC_REASON set (fail:
# another property, or the expected one holds without the dropped
# assertions; noverdict: a recheck ran out of time or memory).
# RUN_RECHECKS (environment): at most that many rechecks (3).
mc_expected_violation() {
  local name="$1" log="$2" property="$3" first loc i=0 rlog="$2" chain="" usage="$MC_USAGE"
  local claims="$2.claims" drop="$2.drop"
  shift 3
  MC_RECHECK_NOTE=""
  rm -f "$claims.all" "$claims.builtin" "$drop" "$log".recheck*
  while :; do
    first=$(mc_violation_line "$rlog" 2)
    if [ "$first" = "$property" ]; then
      (( i > 0 )) && MC_RECHECK_NOTE=" (recheck $i; first without: $chain)"
      return 0
    fi
    loc=$(mc_violation_line "$rlog" 1)
    # Only a harness assertion is dropped (mc-recheck.sh checks this too,
    # with ESBMC's claim listing): a first violation in the sources, a
    # library model or a check ESBMC adds during symbolic execution
    # (dereference, alignment, unwinding) decides the verdict as before.
    if [ -z "$first" ] || { [[ "$loc" != "file ../harness/"* ]] && [[ "$loc" != "file $ACXX_WORK/"* ]]; } ||
        (( i >= ${RUN_RECHECKS:-3} )); then
      break
    fi
    i=$((i + 1))
    printf '%s\n' "$first" >> "$drop"
    chain="${chain:+$chain | }$first"
    rlog="$log.recheck$i"
    MC_RECHECK=1 MC_RECHECK_WORK="$ACXX_WORK" mc_run "$name#recheck$i" "$rlog" ./mc-recheck.sh "$claims" "$drop" "$@"
    usage="$usage; recheck $i: $MC_USAGE"
    MC_USAGE="$usage"
    case "$MC_VERDICT" in
      pass)
        MC_VERDICT=fail
        MC_REASON="another property is violated (expected: $property); without the harness assertions it violates first ($chain) the expected property holds (recheck $i: $rlog)"
        return 1 ;;
      noverdict)
        MC_REASON="another property is violated first ($chain); its recheck $i: $MC_REASON (expected: $property)"
        return 1 ;;
    esac
    if [ "$MC_REASON" != "property violated" ]; then
      MC_REASON="another property is violated first ($chain); its recheck $i: $(grep -m1 '^mc-recheck:' "$rlog" || echo "$MC_REASON") (expected: $property)"
      return 1
    fi
  done
  MC_VERDICT=fail
  MC_REASON="another property is violated (expected: $property)${chain:+; rechecked without: $chain; then: $first}"
  return 1
}
