# Copyright (C) 2026 Toit contributors.
# The exit status of a battery's run (sourced).
#
# A battery captures the status of the run itself, not of the filter after
# it: `out=$(RUN 2>&1 | FILTER; exit "${PIPESTATUS[0]}"); status=$?` (the
# subshell exits with the status of the pipeline's first command). Until
# 2026-12-30 the batteries read `${PIPESTATUS[0]}` after the assignment,
# which is the status of the last command of the substituted pipeline
# (grep: 1 when nothing was printed), so no check on a status could fire.
#
# signal_flag STATUS...: prints "  <<< SIGNAL/EXIT N" for the first STATUS
# above 128 (a run killed by signal N-128, e.g. 139: SIGSEGV, 134: SIGABRT),
# and nothing otherwise. A run whose output looks normal but that crashed
# while exiting is then still a finding. (124, a timeout, is reported by the
# battery as TIMEOUT; 1 is a refused program or an uncaught exception.)
signal_flag () {
  local s
  for s in "$@"; do
    if [[ "$s" =~ ^[0-9]+$ ]] && [ "$s" -gt 128 ]; then
      printf '  <<< SIGNAL/EXIT %s' "$s"
      return
    fi
  done
}
