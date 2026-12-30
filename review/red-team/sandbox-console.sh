# Copyright (C) 2026 Toit contributors.
# The console prefix of a sandbox, for the batteries that compare what an
# untrusted run printed (sourced).
#
# Since round 5 the system process writes every console line of a
# sandboxed program as "[sandbox N] LINE" (N: the sandbox's group id;
# system/services.toit, SandboxPrintServiceProvider.write-console_), so
# that a sandbox cannot print a line that looks like the system's. The
# batteries' expectations are the program's lines. `untrusted_console`
# filters the output of an untrusted run (stdin to stdout, line by line,
# so line numbers stay): a line that starts with the prefix loses exactly
# the prefix (once: a forged prefix printed by the program stays); any
# other line gets the marker "{no prefix} " in front. So:
#   - a program line printed without the prefix (the hardening undone)
#     carries the marker and no longer matches its expectation;
#   - the lines that are not the program's console output keep showing
#     where they come from: the VM's own messages (a rejection, a stuck
#     state; the verdicts find those by pattern), a trace the system
#     process prints for the sandbox, sanitizer reports (still found by
#     the crash patterns, which match anywhere in a line);
#   - the comparison windows (the first 40, 48 or 120 characters) cover
#     the same program output as before the prefix.
# Trusted runs are not filtered: their lines must stay without a prefix,
# and their expectations have none.
untrusted_console () {
  sed -E -e 's/^\[sandbox [0-9]+\] //' -e 't' -e 's/^/{no prefix} /'
}
